/*
 * AkiosMetal: Metal's plug-in for the Mali-G715, built the way Apple's AGXMetal is -- its classes are subclasses of
 * IOGPU.framework's IOGPUMetal* classes, which talk to the kernel's IOGPU (akios_iogpu.cpp) for memory, queues,
 * submission, completion and events. What is ours is the Mali's command generation, the compiler and the formats: the
 * Mali core (hakios-metal's src/mali, opened over IOGPU's own connection with hakios_metal_open_iogpu).
 *
 * The plan: ref/iogpu-research/phase6-plan.md. Here: step A (the device, its queues and command buffers through IOGPU's
 * submission and completion), step B (buffers are IOGPU's resources), step C (blit and compute encoders, plain textures:
 * a command buffer's core work is built into a Mali stream at -commit and named in the arguments' tail).
 *
 *   AkiosMetal.m           device, queue, buffer, command buffer
 *   AkiosMetalTexture.m    textures (the core's layout over IOGPU's texture resource)
 *   AkiosMetalEncoders.m   blit and compute encoders
 *   AkiosMetalState.m      samplers, compute pipelines
 *   AkiosMetalRender.m     render passes, render and parallel render encoders, render pipeline states
 *   AkiosMetalPipelines.m  render pipelines made, reflection, depth/stencil states, argument encoders
 *   AkiosMetalHeap.m       heaps
 *   AkiosMetalLimits.m     the device's answers about itself (feature profile, target architecture, limits)
 */
#import "AkiosMetal.h"

#include <dlfcn.h>
#include <mach/mach_time.h>
#include <execinfo.h>
#include <mach/mach.h>
#include <os/lock.h>
#include <fcntl.h>
#include <os/log.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

/*
 * A line of the plug-in's (11-26): one write to standard error, and -- where standard error is no terminal -- the same
 * line through os_log too. backboardd's first instance on the phone showed none of its plug-in's lines in the console
 * (its restarted one did, and libakios.log's os_log lines of the first one were there): the os_log copy goes the way
 * those went.
 */
/*
 * THE TRACE FILE (11-26): the same lines also go to a file of the process's own, each written at once and synced, so
 * that what a process said survives it even where its standard error and os_log reach no console (backboardd's first
 * instance): /private/var/tmp/akios-metal-NAME-PID.log, else /tmp/..., else the process's temporary directory. Its
 * first line is written when the bundle is loaded, so the file's being there says the plug-in was in that process.
 */
static int akm_trace_fd = -1;
static unsigned akm_devices;     /* devices made in this process (said at a fatal signal) */
static char akm_trace_path[256];

static void
akm_trace_open(void)
{
	char dir[200] = "";
	const char *dirs[3] = { "/private/var/tmp", "/tmp", NULL };

	if (confstr(_CS_DARWIN_USER_TEMP_DIR, dir, sizeof(dir)) > 0) {
		size_t n = strlen(dir);

		if (n > 0 && dir[n - 1] == '/') {
			dir[n - 1] = 0;
		}
		dirs[2] = dir;
	}
	for (int i = 0; i < 3 && akm_trace_fd < 0; i++) {
		if (dirs[i] == NULL || dirs[i][0] == 0) {
			continue;
		}
		snprintf(akm_trace_path, sizeof(akm_trace_path), "%s/akios-metal-%s-%d.log", dirs[i], getprogname(), getpid());
		akm_trace_fd = open(akm_trace_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
	}
	if (akm_trace_fd < 0) {
		akm_trace_path[0] = 0;
	}
}

static void
akm_trace(const char *line, size_t n)
{
	static unsigned retries;

	/* (not openable when the bundle was loaded: tried again with the next few lines) */
	if (akm_trace_fd < 0 && retries < 8) {
		retries++;
		akm_trace_open();
	}
	if (akm_trace_fd >= 0) {
		write(akm_trace_fd, line, n);
		fsync(akm_trace_fd);
	}
}

void
akios_say(const char *format, ...)
{
	char line[1024];
	va_list ap;
	int at;

	at = snprintf(line, sizeof(line), "AkiosMetal: %s: ", getprogname());
	va_start(ap, format);
	vsnprintf(line + at, sizeof(line) - (size_t)at, format, ap);
	va_end(ap);
	write(2, line, strlen(line));
	akm_trace(line, strlen(line));
	if (!isatty(2)) {
		size_t n = strlen(line);

		if (n > 0 && line[n - 1] == '\n') {
			line[n - 1] = 0;
		}
		os_log_error(OS_LOG_DEFAULT, "%{public}s", line);
	}
}

/*
 * EVERY TEXTURE MADE (11-26): backboardd aborts in CoreAnimation's push_surface on the unlock ("found != slist->end ()"),
 * and what CoreAnimation made just before is the question. Each texture this plug-in makes or refuses -- plain, over an
 * IOSurface, over a buffer, a view -- is noted: kind, format, size, usage, storage, the IOSurface, the caller (image +
 * offset: the CoreAnimation function that asked). The first 60 of a process are said as they come (within its first
 * 3 minutes); the last 64 are kept in a ring and said when the process dies of SIGABRT, SIGSEGV or SIGBUS (the
 * handler there before is called after).
 */
struct akm_note {
	uint32_t ms;            /* since the process's first texture */
	const char *kind;
	uint32_t format, width, height, surface, plane;
	uint32_t usage, storage, made;
	void *caller, *texture;
};
#define AKM_RING 64
static struct akm_note akm_ring[AKM_RING];
static unsigned akm_ring_next;
static struct timespec akm_t0;
static struct sigaction akm_before[3];
static const int akm_signals[3] = { SIGABRT, SIGSEGV, SIGBUS };

static void
akm_where(void *caller, char *out, size_t size)
{
	Dl_info where;

	if (caller != NULL && dladdr(caller, &where) != 0 && where.dli_fname != NULL) {
		const char *base = strrchr(where.dli_fname, '/');

		snprintf(out, size, "%s+%#lx", base != NULL ? base + 1 : where.dli_fname,
		    (unsigned long)((uintptr_t)caller - (uintptr_t)where.dli_fbase));
	} else {
		snprintf(out, size, "%p", caller);
	}
}

static void
akm_note_line(const struct akm_note *n, char *out, size_t size)
{
	char where[96], surface[48] = "";

	akm_where(n->caller, where, sizeof(where));
	if (n->surface != 0) {
		snprintf(surface, sizeof(surface), ", IOSurface %u plane %u", n->surface, n->plane);
	}
	snprintf(out, size, "@%u.%03u %s %s: MTLPixelFormat %u, %ux%u, usage %#x, storage %u%s, from %s, texture %p", n->ms / 1000,
	    n->ms % 1000, n->made ? "made" : "REFUSED", n->kind, n->format, n->width, n->height, n->usage, n->storage, surface, where,
	    n->texture);
}

static void
akm_fatal(int signal_number, siginfo_t *info, void *context)
{
	static volatile int dumping;

	if (!dumping) {
		dumping = 1;
		const unsigned next = __atomic_load_n(&akm_ring_next, __ATOMIC_RELAXED);
		const unsigned count = next < AKM_RING ? next : AKM_RING;
		char line[400];
		int n = snprintf(line, sizeof(line), "AkiosMetal: %s: signal %d: %u device(s) made in this process; the last %u textures "
		    "made (of %u), oldest first:\n", getprogname(), signal_number, akm_devices, count, next);

		write(2, line, (size_t)n);
		akm_trace(line, (size_t)n);
		for (unsigned i = next - count; i != next; i++) {
			char body[320];

			akm_note_line(&akm_ring[i % AKM_RING], body, sizeof(body));
			n = snprintf(line, sizeof(line), "AkiosMetal: %s: texture %u %s\n", getprogname(), i, body);
			write(2, line, (size_t)n);
			akm_trace(line, (size_t)n);
		}
	}
	for (int i = 0; i < 3; i++) {
		if (akm_signals[i] != signal_number) {
			continue;
		}
		const struct sigaction *b = &akm_before[i];
		if ((b->sa_flags & SA_SIGINFO) && b->sa_sigaction != NULL) {
			b->sa_sigaction(signal_number, info, context);
			return;
		}
		if (b->sa_handler != SIG_DFL && b->sa_handler != SIG_IGN && b->sa_handler != NULL) {
			b->sa_handler(signal_number);
			return;
		}
	}
	signal(signal_number, SIG_DFL);
	raise(signal_number);
}

/* our handler outermost: put in when the bundle is loaded, and again whenever a texture is noted and somebody else's
 * handler has been put over it since (the one found is then the one called after ours) */
static void
akm_handlers_ensure(void)
{
	for (int i = 0; i < 3; i++) {
		struct sigaction now, action;

		if (sigaction(akm_signals[i], NULL, &now) != 0 || ((now.sa_flags & SA_SIGINFO) && now.sa_sigaction == akm_fatal)) {
			continue;
		}
		memset(&action, 0, sizeof(action));
		action.sa_sigaction = akm_fatal;
		action.sa_flags = SA_SIGINFO | SA_NODEFER;
		sigaction(akm_signals[i], &action, &akm_before[i]);
	}
}

static void
akm_notes_begin(void)
{
	clock_gettime(CLOCK_MONOTONIC, &akm_t0);
}

/* (11-30) every capability answer of this device, said once in backboardd: each method of its class chain that takes
 * no argument, returns a BOOL / integer / float, and whose name asks a capability (supports*, *Supported, *Tier,
 * max*, min*, has*, is*, *Alignment*, *Count, *Size, *Length); compared between the two plug-ins (boot-arg
 * metal_capsdump). */
static void
akm_caps_dump(id device, void (*say)(const char *, ...))
{
	NSMutableDictionary *seen = [NSMutableDictionary dictionary];
	NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
	    @"^(supports|max|min|has|is|are|recommended|sparse|argumentBuffers|readWrite|location|peerCount|gpu|barycentric|programmable|query)|Supported$|Tier$|Alignment|Count$|Size$|Length$|Bytes$"
	    options:0 error:nil];
	for (Class c = object_getClass(device); c != Nil && c != [NSObject class]; c = class_getSuperclass(c)) {
		unsigned n = 0;
		Method *list = class_copyMethodList(c, &n);
		for (unsigned i = 0; i < n; i++) {
			SEL sel = method_getName(list[i]);
			NSString *name = NSStringFromSelector(sel);
			if ([name containsString:@":"] || [name hasPrefix:@"_"] || seen[name] != nil || method_getNumberOfArguments(list[i]) != 2) continue;
			if ([re numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)] == 0) continue;
			char rt[16] = { 0 };
			method_getReturnType(list[i], rt, sizeof(rt));
			IMP imp = method_getImplementation(list[i]);
			NSString *value = nil;
			switch (rt[0]) {
			case 'B': case 'c': case 'C': value = [NSString stringWithFormat:@"%d", (int)((BOOL (*)(id, SEL))imp)(device, sel)]; break;
			case 'i': case 'I': case 's': case 'S': value = [NSString stringWithFormat:@"%u", ((unsigned (*)(id, SEL))imp)(device, sel)]; break;
			case 'q': case 'Q': case 'l': case 'L': value = [NSString stringWithFormat:@"%llu", (unsigned long long)((uint64_t (*)(id, SEL))imp)(device, sel)]; break;
			case 'f': value = [NSString stringWithFormat:@"%g", ((float (*)(id, SEL))imp)(device, sel)]; break;
			case 'd': value = [NSString stringWithFormat:@"%g", ((double (*)(id, SEL))imp)(device, sel)]; break;
			default: continue;
			}
			seen[name] = value;
			say("caps: %s = %s (%s)\n", name.UTF8String, value.UTF8String, class_getName(c));
		}
		free(list);
	}
}

/*
 * (11-30) boot-arg metal_rbtrace: a DIAGNOSTIC of RenderBox (SwiftUI's renderer) in this process -- each call of a few
 * of its entry points said (the first 12 of each), then passed on unchanged. For the lock-screen clock: which way
 * RenderBox goes (RBLayer GPU display, or its CPU path), or whether it is used at all. Nothing is changed.
 */
#include <mach-o/dyld.h>
static int akm_rb_counts[24];
#define AKM_RB_SAY(i, fmt, ...) do { if (akm_rb_counts[i]++ < 12) akios_say("rbtrace: " fmt "\n", ##__VA_ARGS__); } while (0)

static void
akm_rb_hook(Class c, BOOL meta, const char *selName, id block, IMP *orig)
{
	Class k = meta ? object_getClass(c) : c;
	Method m = NULL;
	{
		/* ONLY a method the class defines itself: class_getInstanceMethod also finds inherited ones, and replacing
		 * one of those replaces it for every class (an inherited -init hooked = NSObject's: every process down) */
		unsigned n = 0;
		Method *list = class_copyMethodList(k, &n);
		for (unsigned i = 0; i < n; i++) {
			if (method_getName(list[i]) == sel_registerName(selName)) {
				m = list[i];
				break;
			}
		}
		free(list);
	}
	if (m == NULL) {
		akios_say("rbtrace: %c[%s %s] not found\n", meta ? '+' : '-', class_getName(c), selName);
		return;
	}
	*orig = method_setImplementation(m, imp_implementationWithBlock(block));
}

static IMP akm_rb_o[24];
static void
akm_rb_install(void)
{
	static int done;
	Class rbl = objc_getClass("RBLayer"), rbd = objc_getClass("RBDevice"), rbdl = objc_getClass("RBDisplayList");
	if (done || rbl == Nil || rbd == Nil) {
		return;
	}
	done = 1;
	akios_say("rbtrace: RenderBox present; hooks set\n");
	akm_rb_hook(rbd, YES, "sharedDefaultDevice", ^id(id self) {
		id r = ((id (*)(id, SEL))akm_rb_o[0])(self, sel_registerName("sharedDefaultDevice"));
		AKM_RB_SAY(0, "+[RBDevice sharedDefaultDevice] -> %s", r ? "a device" : "nil");
		if (akm_rb_counts[0] <= 4) {
			void *frames[16];
			int n = backtrace(frames, 16);
			char line[1200];
			size_t at = (size_t)snprintf(line, sizeof(line), "rbtrace:   called from:");
			for (int i = 1; i < n && at < sizeof(line) - 64; i++) {
				Dl_info info;
				if (dladdr(frames[i], &info) && info.dli_fname != NULL) {
					const char *base = strrchr(info.dli_fname, '/');
					at += (size_t)snprintf(line + at, sizeof(line) - at, " %s+%#lx", base ? base + 1 : info.dli_fname,
					    (unsigned long)((uintptr_t)frames[i] - (uintptr_t)info.dli_fbase));
				}
			}
			akios_say("%s\n", line);
		}
		return r;
	}, &akm_rb_o[0]);
	akm_rb_hook(rbd, YES, "sharedDevice:", ^id(id self, id dev) {
		id r = ((id (*)(id, SEL, id))akm_rb_o[1])(self, sel_registerName("sharedDevice:"), dev);
		AKM_RB_SAY(1, "+[RBDevice sharedDevice:%s] -> %s", dev ? object_getClassName(dev) : "nil", r ? "a device" : "nil");
		return r;
	}, &akm_rb_o[1]);
	akm_rb_hook(rbl, NO, "display", ^void(id self) {
		AKM_RB_SAY(2, "-[RBLayer display] %p", self);
		((void (*)(id, SEL))akm_rb_o[2])(self, sel_registerName("display"));
	}, &akm_rb_o[2]);
	akm_rb_hook(rbl, NO, "isDrawableAvailable", ^BOOL(id self) {
		BOOL r = ((BOOL (*)(id, SEL))akm_rb_o[3])(self, sel_registerName("isDrawableAvailable"));
		AKM_RB_SAY(3, "-[RBLayer isDrawableAvailable] %p -> %d", self, r);
		return r;
	}, &akm_rb_o[3]);
	akm_rb_hook(rbl, NO, "_commandBufferError:failedBefore:", ^void(id self, id err, BOOL before) {
		AKM_RB_SAY(4, "-[RBLayer _commandBufferError:%s failedBefore:%d]", [[err description] UTF8String] ?: "nil", before);
		((void (*)(id, SEL, id, BOOL))akm_rb_o[4])(self, sel_registerName("_commandBufferError:failedBefore:"), err, before);
	}, &akm_rb_o[4]);
	akm_rb_hook(rbl, NO, "renderInContext:", ^void(id self, void *ctx) {
		AKM_RB_SAY(5, "-[RBLayer renderInContext:] %p (CPU)", self);
		((void (*)(id, SEL, void *))akm_rb_o[5])(self, sel_registerName("renderInContext:"), ctx);
	}, &akm_rb_o[5]);
	akm_rb_hook(rbl, NO, "setDevice:", ^void(id self, id dev) {
		AKM_RB_SAY(6, "-[RBLayer setDevice:%s] %p", dev ? object_getClassName(dev) : "nil", self);
		((void (*)(id, SEL, id))akm_rb_o[6])(self, sel_registerName("setDevice:"), dev);
	}, &akm_rb_o[6]);
	akm_rb_hook(rbl, NO, "rb_init", ^void(id self) {
		AKM_RB_SAY(7, "-[RBLayer rb_init] %p (%s)", self, object_getClassName(self));
		((void (*)(id, SEL))akm_rb_o[7])(self, sel_registerName("rb_init"));
	}, &akm_rb_o[7]);
	if (rbdl != Nil) {
		akm_rb_hook(rbdl, NO, "renderInContext:options:", ^void(id self, void *ctx, id opts) {
			AKM_RB_SAY(8, "-[RBDisplayList renderInContext:options:] (CPU)");
			((void (*)(id, SEL, void *, id))akm_rb_o[8])(self, sel_registerName("renderInContext:options:"), ctx, opts);
		}, &akm_rb_o[8]);
	}
	{
		/* Metal's own library: the asynchronous function creations RenderBox's pipeline loader uses, each handler
		 * wrapped to say whether (and how) it came back */
		Class lib = objc_getClass("_MTLLibrary");
		if (lib != Nil) {
			akm_rb_hook(lib, NO, "newFunctionWithDescriptor:completionHandler:", ^void(id self, id d, void (^h)(id, NSError *)) {
				NSString *n = [d respondsToSelector:@selector(name)] ? [d name] : nil;
				AKM_RB_SAY(10, "-[MTLLibrary newFunctionWithDescriptor:%s completionHandler:] asked", n.UTF8String ?: "?");
				((void (*)(id, SEL, id, id))akm_rb_o[10])(self, sel_registerName("newFunctionWithDescriptor:completionHandler:"), d,
				    ^(id f, NSError *e) {
					AKM_RB_SAY(11, "  function %s came back: %s%s%s", n.UTF8String ?: "?", f ? "a function" : "nil", e ? " -- " : "",
					    e ? e.localizedDescription.UTF8String : "");
					h(f, e);
				    });
			}, &akm_rb_o[10]);
			akm_rb_hook(lib, NO, "newFunctionWithName:constantValues:completionHandler:", ^void(id self, NSString *n, id v, void (^h)(id, NSError *)) {
				AKM_RB_SAY(12, "-[MTLLibrary newFunctionWithName:%s constantValues:completionHandler:] asked", n.UTF8String ?: "?");
				((void (*)(id, SEL, id, id, id))akm_rb_o[12])(self, sel_registerName("newFunctionWithName:constantValues:completionHandler:"),
				    n, v, ^(id f, NSError *e) {
					AKM_RB_SAY(13, "  function %s came back: %s%s%s", n.UTF8String ?: "?", f ? "a function" : "nil", e ? " -- " : "",
					    e ? e.localizedDescription.UTF8String : "");
					h(f, e);
				    });
			}, &akm_rb_o[12]);
		}
	}
	{
		/* the clock's way under the earlier driver: -[RBDevice renderImageInRect:options:renderer:(completionQueue:handler:)]
		 * -- and RBNullDevice's, a device that draws nothing */
		Class nul = objc_getClass("RBNullDevice");
		Class cls[2] = { rbd, nul };
		for (int k = 0; k < 2; k++) {
			if (cls[k] == Nil) continue;
			const int slot = 14 + k * 2;
			const char *cn = k ? "RBNullDevice" : "RBDevice";
			akm_rb_hook(cls[k], NO, "renderImageInRect:options:renderer:", ^id(id self, CGRect r, id o, id rnd) {
				AKM_RB_SAY(slot, "-[%s renderImageInRect:%.0fx%.0f options:renderer:] (sync)", cn, r.size.width, r.size.height);
				id img = ((id (*)(id, SEL, CGRect, id, id))akm_rb_o[slot])(self, sel_registerName("renderImageInRect:options:renderer:"), r, o, rnd);
				static int forced;
				if (__atomic_add_fetch(&forced, 1, __ATOMIC_RELAXED) <= 6) {
					/* the options, and the image's pixels FORCED on a background queue (drawn into a bitmap): does the
					 * render behind it ever finish, and with what? */
					const int nth = forced;
					akios_say("rbtrace:   image %d: %s, options %s\n", nth, img ? "returned" : "NIL",
					    [[[o description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "] UTF8String] ?: "nil");
					if (img != nil) {
						dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
							size_t (*gw)(void *) = dlsym(RTLD_DEFAULT, "CGImageGetWidth"), (*gh)(void *) = dlsym(RTLD_DEFAULT, "CGImageGetHeight");
							void *(*cs)(void) = dlsym(RTLD_DEFAULT, "CGColorSpaceCreateDeviceRGB");
							void *(*mk)(void *, size_t, size_t, size_t, size_t, void *, uint32_t) = dlsym(RTLD_DEFAULT, "CGBitmapContextCreate");
							void (*draw)(void *, CGRect, void *) = dlsym(RTLD_DEFAULT, "CGContextDrawImage");
							if (!gw || !gh || !cs || !mk || !draw) { akios_say("rbtrace:   image %d: no CoreGraphics here\n", nth); return; }
							const size_t w = gw((__bridge void *)img), h = gh((__bridge void *)img);
							uint8_t *px = calloc(w * h, 4);
							void *space = cs(), *ctx = mk(px, w, h, 8, w * 4, space, 1 /* premultiplied last */);
							akios_say("rbtrace:   image %d: %zux%zu, forcing its pixels ...\n", nth, w, h);
							const uint64_t t0 = mach_absolute_time();
							if (ctx) draw(ctx, (CGRect){ { 0, 0 }, { (CGFloat)w, (CGFloat)h } }, (__bridge void *)img);
							size_t nz = 0;
							for (size_t i = 0; i < w * h * 4; i++) nz += px[i] != 0;
							akios_say("rbtrace:   image %d: pixels came in %llu ms, %zu of %zu bytes not zero\n", nth,
							    (unsigned long long)((mach_absolute_time() - t0) * 125 / 3 / 1000000), nz, w * h * 4);
							free(px);
						});
					}
				}
				return img;
			}, &akm_rb_o[slot]);
			akm_rb_hook(cls[k], NO, "renderImageInRect:options:renderer:completionQueue:handler:", ^void(id self, CGRect r, id o, id rnd, id q, id h) {
				AKM_RB_SAY(slot + 1, "-[%s renderImageInRect:%.0fx%.0f options:renderer:completionQueue:handler:] (async)", cn, r.size.width,
				    r.size.height);
				((void (*)(id, SEL, CGRect, id, id, id, id))akm_rb_o[slot + 1])(self,
				    sel_registerName("renderImageInRect:options:renderer:completionQueue:handler:"), r, o, rnd, q, h);
			}, &akm_rb_o[slot + 1]);
		}
	}
	akm_rb_hook(rbl, NO, "displayWithBounds:callback:", ^void(id self, CGRect b, id cb) {
		AKM_RB_SAY(9, "-[RBLayer displayWithBounds:%.0fx%.0f callback:]", b.size.width, b.size.height);
		((void (*)(id, SEL, CGRect, id))akm_rb_o[9])(self, sel_registerName("displayWithBounds:callback:"), b, cb);
	}, &akm_rb_o[9]);
}

static void
akm_rb_image_added(const struct mach_header *mh, intptr_t slide)
{
	(void)mh; (void)slide;
	akm_rb_install();
}

/*
 * (11-30) What iOS asks our objects for that they do not have: -respondsToSelector:, instancesRespondToSelector: and
 * a message to a missing method all come through +resolveInstanceMethod: first. Each class/selector pair is said once
 * ("lacks"), so the trace lists exactly which of Apple's methods the system probes for and then does without (a NO
 * there is a path quietly not taken). Boot-arg metal_noprobe: off.
 */
static const char *const akm_probe_classes[] = {
	"AkiosMaliDevice", "AkiosMaliCommandQueue", "AkiosMaliCommandBuffer", "AkiosMaliRenderEncoder", "AkiosMaliComputeEncoder",
	"AkiosMaliBlitEncoder", "AkiosMaliParallelRenderEncoder", "AkiosMaliBuffer", "AkiosMaliTexture", "AkiosMaliHeap",
	"AkiosMaliRenderPipelineState", "AkiosMaliComputePipelineState", "AkiosMaliDepthStencilState", "AkiosMaliSamplerState",
	"AkiosMaliArgumentEncoder", "AkiosMaliArgument", "AkiosMaliRenderReflection",
};

static BOOL
akm_probe_resolve(Class self, SEL cmd, SEL sel)
{
	static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
	static CFMutableSetRef seen;
	static unsigned said;
	char key[256];
	const char *name = sel_getName(sel);

	(void)cmd;
	snprintf(key, sizeof(key), "%s %s", class_getName(self), name);
	os_unfair_lock_lock(&lock);
	if (seen == NULL) {
		seen = CFSetCreateMutable(NULL, 0, &kCFTypeSetCallBacks);
	}
	CFStringRef k = CFStringCreateWithCString(NULL, key, kCFStringEncodingUTF8);
	const BOOL fresh = k != NULL && !CFSetContainsValue(seen, k) && said < 600;
	if (fresh) {
		CFSetAddValue(seen, k);
		said++;
	}
	if (k != NULL) {
		CFRelease(k);
	}
	os_unfair_lock_unlock(&lock);
	if (fresh && name[0] != '_' && strncmp(name, "accessibility", 13) != 0) {
		void *caller = __builtin_return_address(0);
		Dl_info info;
		const char *from = dladdr(caller, &info) && info.dli_fname ? strrchr(info.dli_fname, '/') : NULL;
		akios_say("lacks: %s -%s (asked from %s)\n", class_getName(self), name, from ? from + 1 : "?");
	}
	Class up = class_getSuperclass(self);
	BOOL (*super_resolve)(Class, SEL, SEL) = (BOOL (*)(Class, SEL, SEL))method_getImplementation(
	    class_getClassMethod(up, @selector(resolveInstanceMethod:)));
	return super_resolve != NULL ? super_resolve(up, @selector(resolveInstanceMethod:), sel) : NO;
}

static void
akm_probe_install(void)
{
	if (akios_boot_arg("metal_noprobe")) {
		return;
	}
	for (size_t i = 0; i < sizeof(akm_probe_classes) / sizeof(akm_probe_classes[0]); i++) {
		Class c = objc_getClass(akm_probe_classes[i]);
		if (c != Nil) {
			/* (on the metaclass: replaces nothing of ours, overrides the inherited one for this class only) */
			class_addMethod(object_getClass(c), @selector(resolveInstanceMethod:), (IMP)akm_probe_resolve, "c@::");
		}
	}
}

__attribute__((constructor)) static void
akm_loaded(void)
{
	char line[400];
	int n;

	akm_trace_open();
	akm_handlers_ensure();
	akm_probe_install();
	if (akios_boot_arg("metal_rbtrace")) {
		akm_rb_install();
		_dyld_register_func_for_add_image(akm_rb_image_added);
	}
	/* (the probe's own test: one "lacks" line for this made-up selector, or the probe does not work) */
	if (!akios_boot_arg("metal_noprobe")) {
		Class t = objc_getClass("AkiosMaliTexture");
		if (t != Nil) {
			(void)[t instancesRespondToSelector:sel_registerName("akiosProbeSelfTest")];
		}
	}
	n = snprintf(line, sizeof(line), "AkiosMetal: %s: the bundle is loaded in process %d (uid %d); this trace: %s\n", getprogname(),
	    getpid(), getuid(), akm_trace_path[0] ? akm_trace_path : "none could be opened");
	write(2, line, (size_t)n);
	akm_trace(line, (size_t)n);
	os_log_error(OS_LOG_DEFAULT, "%{public}s", line);
	/* (and the console itself, where this process may write it) */
	int console = open("/dev/console", O_WRONLY | O_NOCTTY | O_CLOEXEC);
	if (console >= 0) {
		write(console, line, (size_t)n);
		close(console);
	}
}

void
akios_texture_note(const char *kind, id<MTLTexture> texture, MTLTextureDescriptor *descriptor, IOSurfaceRef surface,
    NSUInteger plane, void *caller)
{
	static pthread_once_t once = PTHREAD_ONCE_INIT;
	static unsigned said;
	struct timespec now;
	struct akm_note n;

	pthread_once(&once, akm_notes_begin);
	akm_handlers_ensure();
	clock_gettime(CLOCK_MONOTONIC, &now);
	memset(&n, 0, sizeof(n));
	n.ms = (uint32_t)((now.tv_sec - akm_t0.tv_sec) * 1000 + (now.tv_nsec - akm_t0.tv_nsec) / 1000000);
	n.kind = kind;
	n.made = texture != nil;
	if (descriptor != nil) {
		n.format = (uint32_t)descriptor.pixelFormat;
		n.width = (uint32_t)descriptor.width;
		n.height = (uint32_t)descriptor.height;
		n.usage = (uint32_t)descriptor.usage;
		n.storage = (uint32_t)descriptor.storageMode;
	} else if (texture != nil) {
		n.format = (uint32_t)texture.pixelFormat;
		n.width = (uint32_t)texture.width;
		n.height = (uint32_t)texture.height;
		n.usage = (uint32_t)texture.usage;
		n.storage = (uint32_t)texture.storageMode;
	}
	n.surface = surface != NULL ? IOSurfaceGetID(surface) : 0;
	n.plane = (uint32_t)plane;
	n.caller = caller;
	n.texture = (__bridge void *)texture;
	akm_ring[__atomic_fetch_add(&akm_ring_next, 1, __ATOMIC_RELAXED) % AKM_RING] = n;
	if (n.ms < 180000 && __atomic_fetch_add(&said, 1, __ATOMIC_RELAXED) < 60) {
		char body[320];

		akm_note_line(&n, body, sizeof(body));
		akios_say("texture %s\n", body);
	}
}

/* ---- the live memory (11-26) ---- */

struct akm_live { const void *owner; uint64_t va, size; uint32_t ms; char what[72]; };
struct akm_gone { uint64_t va, size; uint32_t made_ms, gone_ms; char what[72]; };
static struct akm_live *akm_lives;
static unsigned akm_live_count, akm_live_room;
static struct akm_gone akm_gones[256];
static unsigned akm_gone_next;
static os_unfair_lock akm_live_lock = OS_UNFAIR_LOCK_INIT;

static uint32_t
akm_now_ms(void)
{
	struct timespec now;

	clock_gettime(CLOCK_MONOTONIC, &now);
	return (uint32_t)(now.tv_sec * 1000 + now.tv_nsec / 1000000);
}

void
akios_live_add(const void *owner, uint64_t va, uint64_t size, const char *what)
{
	if (owner == NULL || va == 0 || size == 0) return;
	os_unfair_lock_lock(&akm_live_lock);
	if (akm_live_count == akm_live_room) {
		unsigned room = akm_live_room ? akm_live_room * 2 : 1024;
		struct akm_live *grown = realloc(akm_lives, room * sizeof(*grown));

		if (grown == NULL) {
			os_unfair_lock_unlock(&akm_live_lock);
			return;
		}
		akm_lives = grown;
		akm_live_room = room;
	}
	struct akm_live *e = &akm_lives[akm_live_count++];
	e->owner = owner;
	e->va = va;
	e->size = size;
	e->ms = akm_now_ms();
	snprintf(e->what, sizeof(e->what), "%s", what ? what : "?");
	os_unfair_lock_unlock(&akm_live_lock);
}

void
akios_live_remove(const void *owner)
{
	if (owner == NULL) return;
	os_unfair_lock_lock(&akm_live_lock);
	for (unsigned i = akm_live_count; i-- > 0;) {
		if (akm_lives[i].owner == owner) {
			struct akm_gone *g = &akm_gones[akm_gone_next++ % 256];

			g->va = akm_lives[i].va;
			g->size = akm_lives[i].size;
			g->made_ms = akm_lives[i].ms;
			g->gone_ms = akm_now_ms();
			memcpy(g->what, akm_lives[i].what, sizeof(g->what));
			akm_lives[i] = akm_lives[--akm_live_count];
		}
	}
	os_unfair_lock_unlock(&akm_live_lock);
}

BOOL
akios_live_check(uint64_t va, uint64_t size, char *why, size_t why_size)
{
	BOOL live = NO;

	os_unfair_lock_lock(&akm_live_lock);
	for (unsigned i = 0; i < akm_live_count && !live; i++) {
		live = akm_lives[i].va <= va && va + size <= akm_lives[i].va + akm_lives[i].size;
	}
	if (!live && why != NULL) {
		const uint32_t now = akm_now_ms();
		int at = snprintf(why, why_size, "GPU memory 0x%llx (+%llu) that no live resource of this process covers",
		    (unsigned long long)va, (unsigned long long)size);
		/* the latest resource gone that covered it, and what lives across it now */
		for (unsigned k = 0; k < 256 && at < (int)why_size; k++) {
			const struct akm_gone *g = &akm_gones[(akm_gone_next - 1 - k) % 256];

			if (g->size != 0 && g->va < va + size && va < g->va + g->size) {
				at += snprintf(why + at, why_size - (size_t)at, "; it was %s (0x%llx, %llu bytes), made %u ms and freed %u ms ago",
				    g->what, (unsigned long long)g->va, (unsigned long long)g->size, now - g->made_ms, now - g->gone_ms);
				break;
			}
		}
		for (unsigned i = 0; i < akm_live_count && at < (int)why_size; i++) {
			if (akm_lives[i].va < va + size && va < akm_lives[i].va + akm_lives[i].size) {
				at += snprintf(why + at, why_size - (size_t)at, "; overlapping it now: %s (0x%llx, %llu bytes)", akm_lives[i].what,
				    (unsigned long long)akm_lives[i].va, (unsigned long long)akm_lives[i].size);
				break;
			}
		}
	}
	os_unfair_lock_unlock(&akm_live_lock);
	return live;
}

BOOL
akios_boot_arg(const char *word)
{
	static char args[1024];
	static dispatch_once_t once;

	dispatch_once(&once, ^{
		size_t size = sizeof(args) - 1;

		if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) != 0) {
			args[0] = '\0';
		}
	});
	return strstr(args, word) != NULL;
}

/*
 * A protocol declared by CLS (when this process has it and CLS does not already conform): the public Metal protocols
 * are defined only in the GPU vendor's bundle on this phone, so IOGPU's classes do not conform to them at run time, and
 * clients test it -- MPS's MPSCommandBufferImageCache refuses a command buffer that is not an MTLCommandBuffer, and
 * SpringBoard then read a field of the nil it got (11-26, CA::Display's link callback). The earlier plug-in declared
 * the same set (HakiosMetalCA.m: hm_adopt).
 */
void
akios_adopt(Class cls, Protocol *protocol)
{
	if (protocol != NULL && !class_conformsToProtocol(cls, protocol)) {
		class_addProtocol(cls, protocol);
	}
}

BOOL
akios_strict(void)
{
	const char *env = getenv("AKIOS_METAL_STRICT");

	return env != NULL ? strcmp(env, "1") == 0 : akios_boot_arg("metal_strict");
}

/* ---- the core's memory: IOGPU resources of this device (plan 2.1) ---- */

@interface AkiosMaliBuffer ()
- (void)akWrap:(hakios_metal_device *)core;
@end

@interface AkiosMaliDevice ()
- (id<MTLBuffer>)akiosBuffer:(void *)pointer length:(NSUInteger)length options:(MTLResourceOptions)options
    deallocator:(void (^)(void *, NSUInteger))deallocator wrap:(BOOL)wrap;
@end

/*
 * (11-26) A BUFFER OVER THE CALLER'S MEMORY THE KERNEL REFUSED (kind 0x80: "wiring it failed 0x2", KERN_INVALID_ADDRESS
 * -- the range is not all mapped): who asked (image + offset), and what the task's memory map has there, region by
 * region (start, end, protection, user tag, share mode) -- whether the range runs past an allocation, into a hole or a
 * guard page, or is memory already given back. Said 24 times.
 */
static __thread void *akm_nocopy_caller;

static void
akm_say_client_memory(void *pointer, NSUInteger length, void *caller)
{
	static unsigned said;
	char where[160] = "?", map[600] = "";
	Dl_info info;
	int at = 0;

	if (__atomic_fetch_add(&said, 1, __ATOMIC_RELAXED) >= 24) return;
	if (caller != NULL && dladdr(caller, &info) != 0 && info.dli_fname != NULL) {
		const char *base = strrchr(info.dli_fname, '/');
		snprintf(where, sizeof(where), "%s+0x%lx", base ? base + 1 : info.dli_fname,
		    (unsigned long)((uintptr_t)caller - (uintptr_t)info.dli_fbase));
	}
	vm_address_t addr = (vm_address_t)(uintptr_t)pointer & ~(vm_address_t)(vm_page_size - 1);
	const vm_address_t end = (vm_address_t)(uintptr_t)pointer + length;
	for (unsigned regions = 0; addr < end && regions < 6 && at < (int)sizeof(map) - 120; regions++) {
		vm_size_t size = 0;
		natural_t depth = 0;
		vm_region_submap_info_data_64_t r;
		mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
		vm_address_t found = addr;

		if (vm_region_recurse_64(mach_task_self(), &found, &size, &depth, (vm_region_recurse_info_64_t)&r, &count) != KERN_SUCCESS) {
			at += snprintf(map + at, sizeof(map) - (size_t)at, " [nothing mapped from 0x%llx on]", (unsigned long long)addr);
			break;
		}
		if (found > addr) {
			at += snprintf(map + at, sizeof(map) - (size_t)at, " [HOLE 0x%llx..0x%llx]", (unsigned long long)addr,
			    (unsigned long long)(found < end ? found : end));
			if (found >= end) break;
		}
		at += snprintf(map + at, sizeof(map) - (size_t)at, " [0x%llx..0x%llx prot %d/%d tag %u share %u%s]", (unsigned long long)found,
		    (unsigned long long)(found + size), r.protection, r.max_protection, r.user_tag, r.share_mode, r.is_submap ? " submap" : "");
		addr = found + size;
	}
	akios_say("refused: a buffer over the caller's memory %p + %lu (to %p) from %s: IOGPU made no resource of it; the map there:%s\n",
	    pointer, (unsigned long)length, (void *)((uint8_t *)pointer + length), where, map);
}

/* SIZE bytes for the core (its blit shaders, kernels' code, streams, spill space, staging): an internal buffer of this
 * device -- in IOGPU's connection, so in the address space the streams run in; the core holds it until it gives it back */
static int
akios_memory_alloc(void *context, uint64_t size, uint32_t flags, struct hakios_metal_memory *out)
{
	AkiosMaliDevice *device = (__bridge AkiosMaliDevice *)context;

	(void)flags;   /* (GPU read-only is a hint: the kernel maps every resource for reading and writing alike here) */
	@autoreleasepool {
		AkiosMaliBuffer *buffer = (AkiosMaliBuffer *)[device akiosBuffer:NULL length:(NSUInteger)size
		    options:MTLResourceStorageModeShared deallocator:nil wrap:NO];

		if (buffer == nil || [buffer gpuAddress] == 0 || [buffer contents] == NULL) {
			return -1;
		}
		out->gpu_va = [buffer gpuAddress];
		out->cpu = [buffer contents];
		out->resource_id = [buffer respondsToSelector:@selector(resourceID)] ? [buffer resourceID] : 0;
		out->cookie = (__bridge_retained void *)buffer;
	}
	return 0;
}

static void
akios_memory_free(void *context, void *cookie)
{
	(void)context;
	if (cookie != NULL) {
		id buffer = (__bridge_transfer id)cookie;   /* the last reference: IOGPU's resource goes (trap 1) */

		(void)buffer;
	}
}

@implementation AkiosMaliDevice {
	hakios_metal_device *_akCore;
}

+ (void)load
{
	/* IOGPUMetalDevice asserts that its device conforms to MTLDeviceSPI (a vendor's class declares it) */
	akios_adopt(self, objc_getProtocol("MTLDeviceSPI"));
	akios_adopt(self, @protocol(MTLDevice));
}

/*
 * IOGPU's device first (IOGPUDeviceCreate, the shared memory pools, the mapping thread), then the Mali core over ITS
 * connection: the kernel gives each connection its own GPU address space, so the core's memory and the plug-in's
 * resources must be the same connection's. A core that cannot be opened leaves a device that commits empty command
 * buffers and refuses encoders (said once).
 */
/*
 * THE ACCELERATOR (11-26). backboardd starts before the GPU driver: the display driver publishes a bare IOAcceleratorES
 * ('sgx') so that CoreAnimation finds an accelerator, and HakiosGPU (an IOGPU) comes ~3 s later and retires it. The
 * earlier plug-in served that stand-in with its own path; IOGPU's device cannot be made over it -- IOGPUDeviceCreate
 * fails, Metal answers no device, and CoreAnimation draws with its software renderer for the life of the process. That
 * renderer's CA::OGL::SWContext::create_surface_from_iosurface (-> create_surface_from_data) never calls
 * Context::track_surface, so the first asynchronous layer (the unlock's) aborts in push_surface: "found !=
 * slist->end ()" -- backboardd's first instance, 0 textures made through this plug-in, while the restarted one (made
 * after HakiosGPU) never aborts. So a device asked of an accelerator that is not an IOGPU is made over the IOGPU,
 * waited for up to 30 s.
 */
static io_service_t
akm_iogpu_for(io_service_t port)
{
	if (port != IO_OBJECT_NULL && IOObjectConformsTo(port, "IOGPU")) {
		return port;
	}
	io_name_t cls = "?";

	if (port != IO_OBJECT_NULL) {
		IOObjectGetClass(port, cls);
	}
	for (int waited = 0; waited <= 3000; waited++) {
		io_service_t gpu = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOGPU"));

		if (gpu != IO_OBJECT_NULL) {
			io_name_t gcls = "?";

			IOObjectGetClass(gpu, gcls);
			akios_say("asked for a device over the accelerator %s, not an IOGPU: made over %s instead (waited %d ms for it)\n",
			    cls, gcls, waited * 10);
			return gpu;             /* (its reference kept: the device's for its life) */
		}
		usleep(10000);
	}
	akios_say("asked for a device over the accelerator %s, not an IOGPU, and no IOGPU came in 30 s: no device\n", cls);
	return IO_OBJECT_NULL;
}

- (instancetype)initWithAcceleratorPort:(io_service_t)port
{
	port = akm_iogpu_for(port);
	if (port == IO_OBJECT_NULL) {
		return nil;
	}
	self = [super initWithAcceleratorPort:port];
	if (self == nil) {
		akios_say("IOGPU's device could not be made over the accelerator: no device\n");
		return nil;
	}
	__atomic_fetch_add(&akm_devices, 1, __ATOMIC_RELAXED);
	io_connect_t conn = IOGPUDeviceGetConnect([self deviceRef]);
	struct hakios_metal_memory_ops ops = {
		.context = (__bridge void *)self,      /* not retained: the device owns the core, and closes it in -dealloc */
		.alloc = akios_memory_alloc,
		.free = akios_memory_free,
	};

	_akCore = conn != 0 ? hakios_metal_open_iogpu(conn, &ops) : NULL;
	if (_akCore == NULL) {
		akios_say("the Mali core could not be opened over IOGPU's connection 0x%x: %s; no encoders on this device\n", conn,
		    conn != 0 ? hakios_metal_error() : "no connection");
	}
	{
		io_name_t cls = "?";

		IOObjectGetClass(port, cls);
		akios_say("a device made over the accelerator %s (connection 0x%x): the Mali core %s\n", cls, conn,
		    _akCore != NULL ? "opened" : "NOT opened");
	}
	akm_functions_encode_from_metadata();
	akm_library_stand_ins();
	{
		/* (11-30) does Metal Performance Shaders take this device? (MPSSupportsMTLDevice: what MPS's kernels ask before
		 * anything; a NO makes the blur/glass paths of SpringBoard's poster quietly give up.) Only in a process that
		 * has MPS loaded already, 3 s on, so nothing is loaded for it. */
		__weak id me = self;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
			void *mps = dlopen("/System/Library/Frameworks/MetalPerformanceShaders.framework/MetalPerformanceShaders", RTLD_NOLOAD | RTLD_LAZY);
			BOOL (*supports)(id) = mps != NULL ? (BOOL (*)(id))dlsym(mps, "MPSSupportsMTLDevice") : NULL;
			id dev = me;
			if (dev != nil && akios_boot_arg("metal_capsdump") && strcmp(getprogname(), "backboardd") == 0) {
				static int dumped;
				if (!dumped++) akm_caps_dump(dev, (void (*)(const char *, ...))akios_say);
			}
			if (supports != NULL && dev != nil) {
				akios_say("Metal Performance Shaders %s this device (MPSSupportsMTLDevice)\n", supports(dev) ? "TAKES" : "does NOT take");
			} else {
				akios_say("Metal Performance Shaders: %s\n", mps == NULL ? "not loaded in this process" : "no MPSSupportsMTLDevice");
			}
		});
	}
	return self;
}

- (void)dealloc
{
	hakios_metal_close(_akCore);
}

- (hakios_metal_device *)akCore
{
	return _akCore;
}

- (unsigned int)cmdBufArgsSize
{
	return AKIOS_CB_ARGS_SIZE;
}

- (NSString *)name
{
	/* (11-30) boot-arg metal_name=legacy: the earlier plug-in's name, for a test (the lock-screen clock) */
	if (akios_boot_arg("metal_name=legacy")) {
		return @"Adreno (hakios-metal, chip 0xb8a21020)";
	}
	return @"Mali-G715";
}

- (id<MTLCommandQueue>)newCommandQueueWithDescriptor:(MTLCommandQueueDescriptor *)descriptor
{
	return (id<MTLCommandQueue>)[[AkiosMaliCommandQueue alloc] initWithDevice:self descriptor:descriptor];
}

- (id<MTLCommandQueue>)newCommandQueue
{
	return [self newCommandQueueWithDescriptor:[MTLCommandQueueDescriptor new]];
}

- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)count
{
	MTLCommandQueueDescriptor *descriptor = [MTLCommandQueueDescriptor new];

	descriptor.maxCommandBufferCount = count;
	return [self newCommandQueueWithDescriptor:descriptor];
}

/* (11-30) Residency sets (MTLResidencySet, iOS 18; QuartzCore, MetalKit, VectorKit ... make them): _MTLDevice's
 * -newResidencySetWithDescriptor:error: inits what the vendor's -allocResidencySet hands it, nil without one (so it
 * answered nil here). IOGPU's class does the work; the vendor gives it zeroed resource args, as AGX does. Every
 * resource of this device is mapped for the GPU while it lives, so residency asks nothing more of the kernel. */
- (id)allocResidencySet
{
	return [AkiosMaliResidencySet alloc];
}



/*
 * Buffers: IOGPU's resources (selector 8), made by IOGPUMetalBuffer's initialiser with our (empty, for now) vendor tail
 * after its 0x58-byte header; contents, gpuAddress, purgeability, residency and freeing are IOGPU's. Private storage
 * keeps a processor mapping (0x20000, as AGX asks) while parts of the driver still write such memory themselves. Each
 * buffer of the application's is wrapped for the core (WRAP); the core's own internal ones are not.
 */
- (id<MTLBuffer>)akiosBuffer:(void *)pointer length:(NSUInteger)length options:(MTLResourceOptions)options
    deallocator:(void (^)(void *, NSUInteger))deallocator wrap:(BOOL)wrap
{
	uint8_t args[AKIOS_RESOURCE_ARGS_SIZE] = { 0 };
	NSUInteger sysMemSize = pointer != NULL ? length : round_page(length);

	if (length == 0) {
		return nil;
	}
	if ((options & MTLResourceStorageModeMask) == MTLResourceStorageModePrivate) {
		options |= 0x20000;
	}
	AkiosMaliBuffer *buffer = [[AkiosMaliBuffer alloc] initWithDevice:self pointer:pointer length:length alignment:256
	    options:options sysMemSize:sysMemSize gpuAddress:0 args:args argsSize:sizeof(args) deallocator:deallocator];
	if (buffer != nil && wrap && _akCore != NULL) {
		[buffer akWrap:_akCore];
	}
	if (buffer != nil && [buffer gpuAddress] != 0) {
		char what[72];

		snprintf(what, sizeof(what), "%s of %lu bytes%s", wrap ? "a buffer" : "the core's memory", (unsigned long)length,
		    pointer != NULL ? " over the caller's memory" : "");
		akios_live_add((__bridge void *)buffer, [buffer gpuAddress], pointer != NULL ? length : sysMemSize, what);
	} else if (pointer != NULL) {
		akm_say_client_memory(pointer, length, akm_nocopy_caller);
	}
	return (id<MTLBuffer>)buffer;
}

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
	return [self akiosBuffer:NULL length:length options:options deallocator:nil wrap:YES];
}

- (id<MTLBuffer>)newBufferWithBytes:(const void *)bytes length:(NSUInteger)length options:(MTLResourceOptions)options
{
	id<MTLBuffer> buffer = [self akiosBuffer:NULL length:length options:options deallocator:nil wrap:YES];

	if (buffer != nil && buffer.contents != NULL) {
		memcpy(buffer.contents, bytes, length);
	}
	return buffer;
}

- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length options:(MTLResourceOptions)options
    deallocator:(void (^)(void *, NSUInteger))deallocator
{
	akm_nocopy_caller = __builtin_return_address(0);   /* (said by akm_say_client_memory when the kernel refuses it) */
	id<MTLBuffer> buffer = [self akiosBuffer:pointer length:length options:options deallocator:deallocator wrap:YES];
	akm_nocopy_caller = NULL;
	return buffer;
}

@end

/* ---- buffers ---- */

@implementation AkiosMaliBuffer {
	hakios_metal_buffer *_akCore;   /* the core's wrapper over this memory (no memory of its own) */
}

+ (void)load
{
	akios_adopt(self, @protocol(MTLBuffer));
	akios_adopt(self, objc_getProtocol("MTLResourceSPI"));
}

- (void)akWrap:(hakios_metal_device *)core
{
	_akCore = hakios_metal_buffer_wrap(core, [self gpuAddress], [self contents], [self length],
	    [self respondsToSelector:@selector(resourceID)] ? [self resourceID] : 0);
}

- (hakios_metal_buffer *)akCore
{
	return _akCore;
}

- (void)dealloc
{
	/* (a command buffer that used it holds the wrapper, and this object, until it has completed) */
	akios_live_remove((__bridge void *)self);
	hakios_metal_buffer_free(_akCore);
}

@end

/* ---- queues ---- */

@implementation AkiosMaliCommandQueue

+ (void)load
{
	akios_adopt(self, @protocol(MTLCommandQueue));
}

/* neither IOGPU nor Metal makes the command buffers: the vendor's queue does (AGX: initWithQueue:retainedReferences:) */
- (id<MTLCommandBuffer>)commandBuffer
{
	return (id<MTLCommandBuffer>)[[AkiosMaliCommandBuffer alloc] initWithQueue:self retainedReferences:YES];
}

- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences
{
	return (id<MTLCommandBuffer>)[[AkiosMaliCommandBuffer alloc] initWithQueue:self retainedReferences:NO];
}

- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)descriptor
{
	return (id<MTLCommandBuffer>)[[AkiosMaliCommandBuffer alloc] initWithQueue:self
	    retainedReferences:descriptor.retainedReferences];
}

@end

/* ---- command buffers (plan 1.4, 2.3) ---- */

/*
 * THE RESOURCE LIST (phase 6 step F, its resource part; 11-26). IOGPU tells the kernel what a command buffer uses the way
 * AGX does: a segment in the command buffer's segment list (IOGPUMetalCommandBufferStorageBeginSegment/EndSegment, through
 * -beginSegment: / -endCurrentSegment), whose resource list (-ioGPUResourceList, storage + 0x90) gets each resource with
 * IOGPUResourceListAddResource(list, (char *)resource + IVAR(_res) + 0x20, usage) -- the info there: +8 the resident
 * size (low 56 bits), +0x10 the resource ID. The display needs it: with no write listed the kernel cannot hold a swap
 * until the GPU has drawn the surface (the Setup slide's torn black tiles).
 *
 * One segment a command buffer, opened and closed in -commit with every resource the encoders bound (its kernel command
 * range empty: the work stays the tail's one stream). Usage: bit 0 read, bit 1 write -- render attachments (colour,
 * resolve, depth, stencil) and blit destinations write; what a compute function is given read and write (no reflection
 * of what it writes); what draws bind read. The NoThreshold variant: the plain one leaves out a resource past the list's
 * byte budget, and a surface drawn into must never be left out.
 */
extern void IOGPUResourceListAddResourceNoThreshold(void *list, void *info, uint32_t usage);

@interface IOGPUMetalCommandBuffer (Segments)
- (void)getCurrentKernelCommandBufferPointer:(void **)current end:(void **)end;
- (void)beginSegment:(void *)kernelCommands;
- (void)endCurrentSegment;
- (void *)ioGPUResourceList;
@end

static ptrdiff_t
akm_res_offset(void)
{
	static ptrdiff_t offset = -1;

	if (offset < 0) {
		Ivar ivar = class_getInstanceVariable(objc_getClass("IOGPUMetalResource"), "_res");

		offset = ivar != NULL ? ivar_getOffset(ivar) : 0;
	}
	return offset;
}

@implementation AkiosMaliCommandBuffer {
	struct akios_cb_tail _tail;     /* the stream -commit built (0: no GPU work) */
	hakios_metal_cb *_akCore;       /* what the encoders recorded (NULL: the device has no core) */
	uint64_t _akBorn;               /* (12-01) when it was made (mach time), for the commit statistics */
#define AKM_SEEN 256
	struct { uintptr_t key; unsigned usage; } _akSeen[AKM_SEEN];   /* (12-01) what -akHold: has held already (its fast way) */
	os_unfair_lock _akSeenLock;
	NSMutableArray *_akHeld;        /* what the encoders bound, alive until completion (retained or not: see -akHold:) */
	NSMapTable *_akUsage;           /* each IOGPU resource bound -> its usage bits (for the resource list) */
}

+ (void)load
{
	akios_adopt(self, @protocol(MTLCommandBuffer));
}

- (instancetype)initWithQueue:(id)queue retainedReferences:(BOOL)retained
{
	self = [super initWithQueue:queue retainedReferences:retained];
	if (self == nil) {
		return nil;
	}
	hakios_metal_device *core = [(AkiosMaliDevice *)[queue device] akCore];

	_akBorn = akm_now();
	_akCore = core != NULL ? hakios_metal_cb_new_external(core) : NULL;
	if (_akCore != NULL) {
		/* (a refused piece of work left out, the rest run -- akios_strict) */
		hakios_metal_cb_skip_refused(_akCore, !akios_strict());
	}
	_akHeld = [NSMutableArray new];
	return self;
}

- (void)dealloc
{
	hakios_metal_cb_free(_akCore);
}

- (hakios_metal_cb *)akCore
{
	return _akCore;
}

/* Kept whatever retainedReferences says: the memory under a resource goes at its -dealloc (trap 1), and the kernel keeps
 * it only for work already SUBMITTED then -- a buffer released between encoding and commit would be gone under the GPU.
 * (Apple's way, a reference per resource taken by the kernel from the segment lists, is step F.) */
- (void)akHold:(id)object
{
	[self akHold:object usage:AKIOS_USE_READ];
}

- (void)akHold:(id)object usage:(unsigned)usage
{
	if (object != nil) {
		/* (12-01) held already with this use, by this command buffer: nothing to do. A draw holds ~10 objects, the
		 * same ones draw after draw; the full way below (a lock, an array, a map, a number object) took 19 us of every
		 * draw, 1.5 ms of a window-server frame. A small direct-mapped memory of what was held; a miss takes the full
		 * way, which is always right. */
		const uintptr_t key = (uintptr_t)(__bridge void *)object;
		const unsigned slot = (unsigned)((key >> 4) ^ (key >> 12)) & (AKM_SEEN - 1);
		os_unfair_lock_lock(&_akSeenLock);
		const bool seen = _akSeen[slot].key == key && (_akSeen[slot].usage & usage) == usage;
		os_unfair_lock_unlock(&_akSeenLock);
		if (seen) return;
		@synchronized (_akHeld) {
			[_akHeld addObject:object];
			if ([object isKindOfClass:[IOGPUMetalResource class]]) {
				if (_akUsage == nil) {
					_akUsage = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality |
					    NSPointerFunctionsStrongMemory valueOptions:NSPointerFunctionsStrongMemory];
				}
				NSNumber *had = [_akUsage objectForKey:object];
				usage |= had.unsignedIntValue;
				[_akUsage setObject:@(usage) forKey:object];
			}
		}
		os_unfair_lock_lock(&_akSeenLock);
		_akSeen[slot].key = key;
		_akSeen[slot].usage = usage;
		os_unfair_lock_unlock(&_akSeenLock);
	}
}

/* the segment of every resource bound (above): before IOGPU's commit, which sends the segment list with the command
 * buffer */
- (void)akListResources
{
	void *current = NULL, *end = NULL;
	const ptrdiff_t res = akm_res_offset();
	unsigned listed = 0, written = 0, skipped = 0;

	if (res <= 0) {
		AK_ONCE("refused: IOGPUMetalResource has no _res ivar here: no resource list is sent with command buffers\n");
		return;
	}
	[self getCurrentKernelCommandBufferPointer:&current end:&end];
	if (current == NULL) {
		AK_ONCE("refused: the command buffer has no kernel command buffer: no resource list is sent\n");
		return;
	}
	[self beginSegment:current];
	void *list = [self ioGPUResourceList];
	@synchronized (_akHeld) {
		for (id object in _akUsage) {
			const unsigned usage = [[_akUsage objectForKey:object] unsignedIntValue];
			uint8_t *info = (uint8_t *)(__bridge void *)object + res + 0x20;

			if (*(const uint32_t *)(info + 0x10) == 0) {    /* (no resource ID: not one of the kernel's) */
				skipped++;
				continue;
			}
			IOGPUResourceListAddResourceNoThreshold(list, info, usage);
			listed++;
			written += (usage & AKIOS_USE_WRITE) != 0;
		}
	}
	[self endCurrentSegment];
	static unsigned said;
	if (said < 4 && written != 0) {
		said++;
		akios_say("a command buffer's resource list: %u resources, %u written, %u without an ID left out (one segment)\n", listed,
		    written, skipped);
	}
}

- (void)fillCommandBufferArgs:(void *)args commandQueue:(id)queue
{
	[super fillCommandBufferArgs:args commandQueue:queue];
	memcpy((uint8_t *)args + 0x30, &_tail, sizeof(_tail));
}

/* IOGPU calls this before every event command and at commit: an open encoder's segment is closed here (step F) */
- (void)commitEncoder
{
}

/* The core's work built into a Mali stream (in the core's memory, IOGPU resources of this connection), named in the
 * tail, BEFORE IOGPU's commit: the submission may be batched with others' and calls -fillCommandBufferArgs: then. A
 * command buffer the core refused (a refused copy, dispatch ...) is committed empty and ends in error at completion. */
/*
 * (12-01) WHERE A COMMAND BUFFER'S PROCESSOR TIME GOES, said every 5 s in a process that commits them (boot-arg
 * metal_cpustats): from its making to commit (the client's encoding through us), and inside -commit: the resource
 * list, the live check, the core's build of the Mali stream, IOGPU's own commit. The window server's ~7.5 ms a frame
 * between its tick and its swap is mostly these.
 */
uint64_t akm_cpu_abs[8], akm_cpu_n[8];
int akm_cpustats_on;
extern int hakios_metal_laps_on;

__attribute__((constructor)) static void
akm_cpustats_init(void)
{
	akm_cpustats_on = hakios_metal_laps_on = akios_boot_arg("metal_cpustats");
}

static void
akm_commit_stats(const uint64_t t[6], uint64_t born, unsigned draws)
{
	static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
	static uint64_t sum[6], n, since, worst, drawSum;
	if (!akm_cpustats_on) return;
	os_unfair_lock_lock(&lock);
	sum[0] += t[0] - born;
	for (int i = 1; i < 6; i++) sum[i] += t[i] - t[i - 1];
	if (t[5] - born > worst) worst = t[5] - born;
	n++;
	drawSum += draws;
	if (since == 0) since = t[5];
	if ((t[5] - since) * 125 / 3 >= 5000000000ull) {
#define US(x) ((unsigned long long)((x) * 125 / 3 / 1000 / n))
		akios_say("cpustats: %llu command buffers in 5 s (%llu draws each): made-to-commit %llu us, then commit: encoder end %llu, "
			  "resource list %llu, live check %llu, stream build %llu, IOGPU commit %llu us; the longest %llu us in all\n",
			  (unsigned long long)n, (unsigned long long)(drawSum / n), US(sum[0]), US(sum[1]), US(sum[2]), US(sum[3]), US(sum[4]), US(sum[5]),
			  (unsigned long long)(worst * 125 / 3 / 1000));
		{
			static const char *const kind[8] = { "draws", "pass begins", "pass ends", "pipeline sets", "draw: holds", "draw: core handles", "draw: program for content", "draw: debug hooks" };
			char line[900]; int at = 0;
			for (int i = 0; i < 8; i++) {
				const uint64_t a = __atomic_exchange_n(&akm_cpu_abs[i], 0, __ATOMIC_RELAXED), c = __atomic_exchange_n(&akm_cpu_n[i], 0, __ATOMIC_RELAXED);
				at += snprintf(line + at, sizeof(line) - at, " %s %llu a buffer, %llu us a buffer (%llu ns each);", kind[i], (unsigned long long)(c / n),
				    (unsigned long long)(a * 125 / 3 / 1000 / n), (unsigned long long)(c ? a * 125 / 3 / c : 0));
			}
			akios_say("cpustats: inside the driver:%s\n", line);
			{
				extern uint64_t hakios_metal_laps[16], hakios_metal_lap_n[16];
				static const char *const lap[8] = { "", "attachment checks", "program checks", "record+push words", "textures+resources", "targets+depth", "vertex setup", "push+retains" };
				at = 0;
				for (int i = 1; i < 8; i++) {
					const uint64_t a = __atomic_exchange_n(&hakios_metal_laps[i], 0, __ATOMIC_RELAXED), c = __atomic_exchange_n(&hakios_metal_lap_n[i], 0, __ATOMIC_RELAXED);
					at += snprintf(line + at, sizeof(line) - at, " %s %llu ns;", lap[i], (unsigned long long)(c ? a / c : 0));
				}
				akios_say("cpustats: the core's draw, each:%s\n", line);
			}
		}
#undef US
		memset(sum, 0, sizeof(sum));
		n = worst = drawSum = 0;
		since = t[5];
	}
	os_unfair_lock_unlock(&lock);
}

- (void)commit
{
	uint64_t akT[6];
	akT[0] = akm_now();
	[self commitEncoder];
	akT[1] = akm_now();
	if (!akios_boot_arg("metal_nolist")) {
		[self akListResources];
	}
	akT[2] = akm_now();
	if (_akCore != NULL && !akios_boot_arg("metal_nolivecheck")) {
		/* (11-26) what the work names, still there? A use after free fails the command buffer here, said with what
		 * the memory was -- not a GPU fault that also takes the submissions after it */
		static uint64_t va[1024], size[1024];
		static os_unfair_lock checking = OS_UNFAIR_LOCK_INIT;
		char why[600];

		os_unfair_lock_lock(&checking);
		const unsigned n = hakios_metal_cb_ranges(_akCore, va, size, 1024);
		for (unsigned i = 0; i < n; i++) {
			if (!akios_live_check(va[i], size[i], why, sizeof(why))) {
				static unsigned said;
				const unsigned k = said++;
				if (k < 24 || (k & (k - 1)) == 0) {
					akios_say("refused: a command buffer (%s) whose work uses %s; the command buffer is failed, nothing of it "
					    "goes to the GPU (%u times)\n", [[(id<MTLCommandBuffer>)self label] UTF8String] ?: "no label", why, k + 1);
				}
				hakios_metal_cb_fail(_akCore, "its work uses GPU memory no live resource covers (a use after free)");
				break;
			}
		}
		os_unfair_lock_unlock(&checking);
	}
	akT[3] = akm_now();
	unsigned akDraws = 0;
	if (_akCore != NULL) {
		uint64_t va = 0;
		uint32_t length = 0;

		if (hakios_metal_cb_build(_akCore, &va, &length) == 0) {
			_tail.stream = va;
			_tail.length = length;
		}
	}
	/* (11-30) the first command buffers of a process, committed and completed, said (a process whose rendering stops
	 * after its first one: did that one ever come back?) */
	static uint32_t committed;
	const uint32_t c = __atomic_add_fetch(&committed, 1, __ATOMIC_RELAXED);
	if (c <= 6) {
		akios_say("command buffer %u (%s) committed: stream %u bytes\n", c, [[(id<MTLCommandBuffer>)self label] UTF8String] ?: "no label",
			  _tail.length);
	}
	akT[4] = akm_now();
	[super commit];
	akT[5] = akm_now();
	akm_commit_stats(akT, _akBorn, akDraws);
}

/* The core lets go first (kernels, textures, buffers it held, the stream back to its ring), with IOGPU's status: a
 * GPU fault or a refusal by the kernel is the command buffer's error; then IOGPU and Metal (status, error, handlers).
 * A command buffer the core had already failed ends in error with the core's reason. */
- (void)didCompleteWithStartTime:(uint64_t)start endTime:(uint64_t)end error:(NSError *)error
{
	if (_akCore != NULL) {
		uint32_t status = 0;

		if (error != nil) {
			/* (IOGPU's NSError: the kernel's status or Metal's code for it; a page fault either way when Metal's) */
			status = [error.domain isEqualToString:MTLCommandBufferErrorDomain] && error.code == MTLCommandBufferErrorPageFault ?
			    0xb : error.code != 0 ? (uint32_t)error.code : 1;
		}
		if (hakios_metal_cb_retire(_akCore, status) == HAKIOS_METAL_ERROR && error == nil) {
			const char *why = hakios_metal_cb_error(_akCore);

			error = [NSError errorWithDomain:MTLCommandBufferErrorDomain code:MTLCommandBufferErrorInternal
			    userInfo:@{ NSLocalizedDescriptionKey: [NSString stringWithFormat:@"AkiosMetal: %s", why ? why : "refused"] }];
		}
	}
	{
		static uint32_t completed;
		const uint32_t c = __atomic_add_fetch(&completed, 1, __ATOMIC_RELAXED);
		if (c <= 6) {
			akios_say("command buffer completion %u (%s)%s\n", c, [[(id<MTLCommandBuffer>)self label] UTF8String] ?: "no label",
				  error != nil ? ", in error" : "");
		}
	}
	if (error != nil) {
		/* (11-30) a failed command buffer, said: the first 24 of a process, then every 256th */
		static uint32_t failed;
		uint32_t n = __atomic_add_fetch(&failed, 1, __ATOMIC_RELAXED);
		if (n <= 24 || (n & 255) == 0)
			akios_say("command buffer %s failed (%u so far): %s (code %ld)\n", [(id)self label] ? [[(id)self label] UTF8String] : "(no label)", n,
				  error.localizedDescription.UTF8String ?: "?", (long)error.code);
	}
	[super didCompleteWithStartTime:start endTime:end error:error];
	@synchronized (_akHeld) {
		[_akHeld removeAllObjects];
		[_akUsage removeAllObjects];
		os_unfair_lock_lock(&_akSeenLock);
		memset(_akSeen, 0, sizeof(_akSeen));
		os_unfair_lock_unlock(&_akSeenLock);
	}
}

/* the encoders: ours over IOGPU's bases (plan 1.8); none on a device without its core */
- (id<MTLBlitCommandEncoder>)blitCommandEncoder
{
	if (_akCore == NULL) {
		akios_say("refused: a blit encoder on a device without the Mali core\n");
		return nil;
	}
	return (id<MTLBlitCommandEncoder>)[[AkiosMaliBlitEncoder alloc] initWithAkiosCommandBuffer:self];
}

- (id<MTLBlitCommandEncoder>)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)descriptor
{
	(void)descriptor;   /* (its sample buffers: counters are not served) */
	return [self blitCommandEncoder];
}

- (id<MTLComputeCommandEncoder>)computeCommandEncoder
{
	if (_akCore == NULL) {
		akios_say("refused: a compute encoder on a device without the Mali core\n");
		return nil;
	}
	return (id<MTLComputeCommandEncoder>)[[AkiosMaliComputeEncoder alloc] initWithAkiosCommandBuffer:self];
}

/* sparse textures (the resource state encoder's work) are not served */
- (id<MTLResourceStateCommandEncoder>)resourceStateCommandEncoder
{
	AK_ONCE("refused: a resource state encoder (sparse textures are not served); it returns nil\n");
	return nil;
}

/* (concurrent dispatch is served as serial: stricter ordering than asked for) */
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)type
{
	(void)type;
	return [self computeCommandEncoder];
}

- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)descriptor
{
	(void)descriptor;
	return [self computeCommandEncoder];
}

@end

@implementation AkiosMaliResidencySet

- (instancetype)initWithDevice:(id)device descriptor:(MTLResidencySetDescriptor *)descriptor
{
	uint8_t args[AKIOS_RESOURCE_ARGS_SIZE] = { 0 };

	self = [super initWithDevice:device descriptor:descriptor args:args argsSize:sizeof(args)];
	if (self == nil) {
		akios_say("refused: a residency set: IOGPU's initialiser answered nil\n");
	}
	return self;
}

@end
