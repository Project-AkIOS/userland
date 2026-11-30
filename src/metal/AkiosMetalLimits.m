/*
 * AkiosMetalLimits.m: what the device answers about itself that neither IOGPUMetalDevice nor _MTLDevice does -- the
 * earlier plug-in's answers (HakiosMetalCA.m, HakiosMetalDevice), measured there on the phone. What IOGPUMetalDevice
 * answers itself is left to it: maxBufferLength, registryID, hasUnifiedMemory, currentAllocatedSize,
 * recommendedMaxWorkingSetSize. The rest of the limits (threadgroup memory, argument buffer and read-write texture tiers,
 * supportsFamily: ...) are _MTLDevice's own, from its table for -featureProfile, as they were on the earlier device.
 */
#import "AkiosMetal.h"
#include <sys/sysctl.h>

/* The one struct Metal reads out of a device by raw pointer (MTLDeviceSPI's -targetDeviceInfo: r^{MTLTargetDeviceArch=QI*}):
 * +0x10 is formatted into "<pipelinelib>/pipelines.%s" and must be a C string; +0x08 goes into a cache version */
struct MTLTargetDeviceArch {
	uint64_t target;
	uint32_t version;
	char *name;
};

_Static_assert(sizeof(struct MTLTargetDeviceArch) == 24 && __builtin_offsetof(struct MTLTargetDeviceArch, version) == 8 &&
    __builtin_offsetof(struct MTLTargetDeviceArch, name) == 16, "Metal reads the name at +0x10 and the version at +0x8");

@implementation AkiosMaliDevice (Limits)

/*
 * The profile -[_MTLDevice initLimits] switches on (measured with the earlier plug-in: 0, 1 and 4 to 9 fill the limits
 * table; 2, 3 and 10 to 12 abort inside Apple). 1 claims Apple1, Apple2 and Common1, the least MPS takes (with 0
 * SpringBoard died in MPSDevice::GetMPSDevice). WebKit's processes get 4 (Apple3: WebGL through Metal). Boot-arg
 * metal_profile=N: another one, for a test.
 */
- (NSUInteger)featureProfile
{
	static long profile = -1;

	if (profile < 0) {
		char args[1024] = { 0 };
		size_t size = sizeof(args) - 1;
		const char *at;
		/* (11-30) 4 (Apple3) for every process: render ICBs and tessellation are served now (emulated), and what else
		 * Apple3 promises is to be found by the logs of its users -- alpha testing, by the tester's choice. Boot-arg
		 * metal_profile=1: the earlier Apple1/Apple2 answers */
		long chosen = 4;

		if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) == 0 && (at = strstr(args, "metal_profile=")) != NULL) {
			long n = strtol(at + strlen("metal_profile="), NULL, 10);

			if (n == 0 || n == 1 || (n >= 4 && n <= 9)) {
				chosen = n;
			}
		}
		profile = chosen;
	}
	return (NSUInteger)profile;
}

/*
 * (11-30) Apple3's table answers YES to these, which the Mali core does not serve yet; each NO keeps callers off a path
 * that would be refused (driver-coverage.md DEFERRED lists them):
 *   extended-range 10-bit formats -- CoreAnimation then backs layers with two-plane XR10 surfaces (formats 542, 550:
 *     colour plus a separate alpha plane), which emptied Control Center and blacked the widgets;
 *   3D ASTC (2D ASTC is served); comparison samplers (refused by the core's sampler).
 */
- (BOOL)supportsExtendedXR10Formats { return NO; }
- (BOOL)supports3DASTCTextures { return NO; }
- (BOOL)supportsSamplerCompareFunction { return NO; }

/* (a 2D multisample texture is made of 4 samples, 2 served as 4: the core's) */
- (BOOL)supportsTextureSampleCount:(NSUInteger)sampleCount
{
	return sampleCount == 1 || sampleCount == 2 || sampleCount == 4;
}

- (BOOL)supportsSampleCount:(NSUInteger)sampleCount
{
	return [self supportsTextureSampleCount:sampleCount];
}

/* (IOGPU answers this too; vertex amplification is not served: profile 0's own count, 1) */
- (BOOL)supportsVertexAmplificationCount:(NSUInteger)count
{
	return count <= 1;
}

/* no render target is drawn rotated here */
- (BOOL)supportsRenderTargetTextureRotation
{
	return NO;
}

/* a kernel's threadgroup: up to 1024 threads (fewer for a kernel with many registers: its pipeline's
 * maxTotalThreadsPerThreadgroup says so) */
- (MTLSize)maxThreadsPerThreadgroup
{
	return MTLSizeMake(1024, 1024, 1024);
}

/* the Mali samples linear rows only from 64-byte multiples (plan 1.2: CoreAnimation sizes IOSurfaces by it) */
- (NSUInteger)minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)format
{
	(void)format;
	return 64;
}

/*
 * The linear and IOSurface texture alignments _mtlValidateStrideTextureParameters checks a texture's rows and start
 * against (Metal 1a567a970: IOGPUMetalTexture's IOSurface and buffer initialisers call it). _MTLDevice answers each
 * from its limits table (+0xa0..+0xb0, +4, +8), which the profiles left 0 here, and the validation then asserted
 * "bytesPerRow (256) must be aligned to 0 bytes". The Mali reads linear rows from 64-byte multiples, read-only or not.
 */
- (NSUInteger)linearTextureAlignmentBytes { return 64; }
- (NSUInteger)deviceLinearTextureAlignmentBytes { return 64; }
- (NSUInteger)deviceLinearReadOnlyTextureAlignmentBytes { return 64; }
- (NSUInteger)iosurfaceTextureAlignmentBytes { return 64; }
- (NSUInteger)iosurfaceReadOnlyTextureAlignmentBytes { return 64; }
- (NSUInteger)linearTextureArrayAlignmentBytes { return 64; }
- (NSUInteger)linearTextureArrayAlignmentSlice { return 64; }

/* (a texture over a buffer's rows, -[MTLBuffer newTextureWithDescriptor:offset:bytesPerRow:]: the same 64 bytes;
 * IconRendering asks it beside the linear alignment, and the selector unanswered aborted iconservicesagent) */
- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)format
{
	(void)format;
	return 64;
}

/* the rest of <MTLDevice> neither IOGPUMetalDevice nor _MTLDevice answers (a protocol-wide diff of the 27.2 SDK
 * against their method lists, 11-26): an internal GPU, never removed, no sparse textures, threadgroup memory as the
 * core's front end lays it (32 KiB) */
- (BOOL)isLowPower { return NO; }
- (BOOL)isHeadless { return NO; }
- (BOOL)isRemovable { return NO; }
- (BOOL)isDepth24Stencil8PixelFormatSupported { return NO; }
- (NSUInteger)maxThreadgroupMemoryLength { return 32768; }
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format sampleCount:(NSUInteger)samples
{
	(void)type; (void)format; (void)samples;
	return MTLSizeMake(0, 0, 0);
}
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format sampleCount:(NSUInteger)samples
    sparsePageSize:(MTLSparsePageSize)size
{
	(void)type; (void)format; (void)samples; (void)size;
	return MTLSizeMake(0, 0, 0);
}

/* _MTLDevice's own answer is a NULL its caller dereferences: a real struct, named after the GPU (Metal then looks for a
 * pipelines.Mali-G715 library, finds none, and carries on) */
- (const struct MTLTargetDeviceArch *)targetDeviceInfo
{
	static char name[] = "Mali-G715";
	static struct MTLTargetDeviceArch target = { 0, 0, name };

	return &target;
}

/*
 * +[MTLLoader sliceIDForDevice:...] (iOS 27) picks a binary archive's slice by this and asserts when there is none: an
 * architecture of no Apple GPU (CPU type 0x7f000048) matches no slice, and the shaders are compiled from their AIR.
 */
- (id)targetDeviceArchitecture
{
	static id architecture;
	static dispatch_once_t once;

	dispatch_once(&once, ^{
		Class cls = objc_getClass("MTLTargetDeviceArchitecture");

		if (cls != Nil) {
			architecture = [[cls alloc] init];
			@try {
				[architecture setValue:@(0x7f000048u) forKey:@"cpuType"];
				[architecture setValue:@(0) forKey:@"subType"];
				[architecture setValue:@(0) forKey:@"version"];
				[architecture setValue:@(0) forKey:@"driverVersion"];
			} @catch (NSException *e) {
				akios_say("targetDeviceArchitecture: %s\n", e.reason.UTF8String);
			}
		}
	});
	return architecture;
}

@end
