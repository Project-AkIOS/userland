/*
 * AkiosMetalIndirect.m: indirect command buffers (MTLIndirectCommandBuffer, Metal's Apple3 render ICBs and the compute
 * ones), emulated: commands encoded by the processor are kept here, and -executeCommandsInBuffer:withRange: replays
 * them through the encoder's own methods (pipeline, buffers, state, draw or dispatch) -- the Mali draws them as any
 * other. What the processor cannot see is refused by name: commands encoded by the GPU (an ICB in an argument buffer),
 * an execution range read from a GPU buffer, and mesh draws.
 *
 * Inheritance as Metal's: with inheritPipelineState / inheritBuffers / the iOS 26 state flags YES, a command uses what
 * the encoder has bound; with NO, the command's own (which it must set) replaces it for its draw. Buffers a command
 * sets are bound for its draw only in the sense Metal gives them: after -executeCommandsInBuffer: the encoder's
 * bindings are undefined, as Apple documents, and are not restored.
 */
#import "AkiosMetal.h"

enum { AKM_ICB_BUFFERS = 31 };

enum akm_icb_kind {
	AKM_ICB_NONE = 0,               /* reset: skipped */
	AKM_ICB_DRAW,
	AKM_ICB_DRAW_INDEXED,
	AKM_ICB_DRAW_PATCHES,
	AKM_ICB_DRAW_INDEXED_PATCHES,
	AKM_ICB_DISPATCH_GROUPS,
	AKM_ICB_DISPATCH_THREADS,
};

/* one command (processor-side), as -indirectRenderCommandAtIndex: / -indirectComputeCommandAtIndex: fill it */
struct akm_icb_command {
	enum akm_icb_kind kind;
	MTLPrimitiveType primitive;
	NSUInteger start, count, instances, baseInstance;
	NSInteger baseVertex;
	MTLIndexType indexType;
	NSUInteger indexOffset;
	MTLSize grid, group;
	NSUInteger patchControlPoints, patchIndexOffset, tessFactorOffset, tessFactorStride;
	BOOL barrier;
	/* (the state the iOS 26 flags let a command carry; set: it was given) */
	BOOL hasCull, hasWinding, hasFill, hasClip, hasDepthBias;
	MTLCullMode cull;
	MTLWinding winding;
	MTLTriangleFillMode fill;
	MTLDepthClipMode clip;
	float bias[3];
	NSUInteger threadgroupMemory[AKM_ICB_BUFFERS];
	NSUInteger offsets[3][AKM_ICB_BUFFERS];         /* [0] vertex / kernel, [1] fragment */
	NSUInteger strides[3][AKM_ICB_BUFFERS];         /* (supportDynamicAttributeStride) */
};

/* the objects a command refers to (strong, beside the plain struct) */
@interface AkiosMaliICBSlot : NSObject {
@public
	id pipeline, depthStencil, indexBuffer, patchIndexBuffer, tessFactorBuffer;
	id buffers[3][AKM_ICB_BUFFERS];
}
@end
@implementation AkiosMaliICBSlot
@end

@interface AkiosMaliIndirectCommandBuffer : NSObject <MTLIndirectCommandBuffer> {
@public
	id<MTLDevice> _device;
	MTLIndirectCommandBufferDescriptor *_descriptor;
	NSUInteger _count;
	struct akm_icb_command *_commands;
	NSMutableArray<AkiosMaliICBSlot *> *_slots;
	uint64_t _uid;
}
@property (copy, atomic) NSString *label;
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLIndirectCommandBufferDescriptor *)descriptor count:(NSUInteger)count
			options:(MTLResourceOptions)options;
@end

@interface AkiosMaliIndirectCommand : NSObject <MTLIndirectRenderCommand, MTLIndirectComputeCommand> {
@public
	AkiosMaliIndirectCommandBuffer *_icb;      /* (strong: the command outlives nothing it writes into) */
	NSUInteger _index;
}
@end

static uint64_t akm_icb_next_uid = 1;

@implementation AkiosMaliIndirectCommandBuffer {
	MTLResourceOptions _options;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLIndirectCommandBufferDescriptor *)descriptor count:(NSUInteger)count
			options:(MTLResourceOptions)options
{
	self = [super init];
	if (self == nil) {
		return nil;
	}
	_device = device;
	_descriptor = [descriptor copy];
	_count = count;
	_options = options;
	_commands = calloc(count ? count : 1, sizeof(*_commands));
	_slots = [NSMutableArray arrayWithCapacity:count];
	for (NSUInteger i = 0; i < count; i++) {
		[_slots addObject:[AkiosMaliICBSlot new]];
	}
	_uid = __atomic_fetch_add(&akm_icb_next_uid, 1, __ATOMIC_RELAXED);
	return _commands != NULL ? self : nil;
}

- (void)dealloc
{
	free(_commands);
}

/* <MTLIndirectCommandBuffer> */
- (NSUInteger)size { return _count; }
- (MTLResourceID)gpuResourceID { MTLResourceID r = { ._impl = (0xAC1Bull << 48) | _uid }; return r; }

- (void)resetWithRange:(NSRange)range
{
	for (NSUInteger i = range.location; i < NSMaxRange(range) && i < _count; i++) {
		memset(&_commands[i], 0, sizeof(_commands[i]));
		_slots[i] = [AkiosMaliICBSlot new];
	}
}

- (id<MTLIndirectRenderCommand>)indirectRenderCommandAtIndex:(NSUInteger)index
{
	if (index >= _count) {
		akios_say("refused: indirect command %lu of an indirect command buffer of %lu\n", (unsigned long)index, (unsigned long)_count);
		return nil;
	}
	AkiosMaliIndirectCommand *c = [AkiosMaliIndirectCommand new];
	c->_icb = self;
	c->_index = index;
	return c;
}

- (id<MTLIndirectComputeCommand>)indirectComputeCommandAtIndex:(NSUInteger)index
{
	return (id<MTLIndirectComputeCommand>)[self indirectRenderCommandAtIndex:index];
}

/* <MTLResource>: processor memory of its own; nothing for the GPU to keep resident */
- (id<MTLDevice>)device { return _device; }
- (MTLCPUCacheMode)cpuCacheMode { return (MTLCPUCacheMode)((_options & MTLResourceCPUCacheModeMask) >> MTLResourceCPUCacheModeShift); }
- (MTLStorageMode)storageMode { return (MTLStorageMode)((_options & MTLResourceStorageModeMask) >> MTLResourceStorageModeShift); }
- (MTLHazardTrackingMode)hazardTrackingMode { return MTLHazardTrackingModeTracked; }
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { (void)state; return MTLPurgeableStateNonVolatile; }
- (id<MTLHeap>)heap { return nil; }
- (NSUInteger)heapOffset { return 0; }
- (NSUInteger)allocatedSize { return _count * sizeof(struct akm_icb_command); }
- (void)makeAliasable { }
- (BOOL)isAliasable { return NO; }
- (kern_return_t)setOwnerWithIdentity:(task_id_token_t)identity { (void)identity; return KERN_SUCCESS; }

- (struct akm_icb_command *)akCommand:(NSUInteger)i { return &_commands[i]; }
- (AkiosMaliICBSlot *)akSlot:(NSUInteger)i { return _slots[i]; }

@end

#define CMD (&_icb->_commands[_index])
#define SLOT (_icb->_slots[_index])

@implementation AkiosMaliIndirectCommand

static BOOL
akm_icb_index_ok(NSUInteger index, const char *what)
{
	if (index >= AKM_ICB_BUFFERS) {
		akios_say("refused: an indirect command's %s at index %lu (31 is the most)\n", what, (unsigned long)index);
		return NO;
	}
	return YES;
}

/* ---- render ---- */
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)state { SLOT->pipeline = state; }
- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (akm_icb_index_ok(index, "vertex buffer")) { SLOT->buffers[0][index] = buffer; CMD->offsets[0][index] = offset; }
}
- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index
{
	if (akm_icb_index_ok(index, "vertex buffer")) {
		SLOT->buffers[0][index] = buffer; CMD->offsets[0][index] = offset; CMD->strides[0][index] = stride;
	}
}
- (void)setFragmentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (akm_icb_index_ok(index, "fragment buffer")) { SLOT->buffers[1][index] = buffer; CMD->offsets[1][index] = offset; }
}
- (void)drawPrimitives:(MTLPrimitiveType)primitive vertexStart:(NSUInteger)start vertexCount:(NSUInteger)count instanceCount:(NSUInteger)instances
	  baseInstance:(NSUInteger)baseInstance
{
	CMD->kind = AKM_ICB_DRAW; CMD->primitive = primitive; CMD->start = start; CMD->count = count; CMD->instances = instances;
	CMD->baseInstance = baseInstance;
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitive indexCount:(NSUInteger)count indexType:(MTLIndexType)indexType
		  indexBuffer:(id<MTLBuffer>)indexBuffer indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instances
		   baseVertex:(NSInteger)baseVertex baseInstance:(NSUInteger)baseInstance
{
	CMD->kind = AKM_ICB_DRAW_INDEXED; CMD->primitive = primitive; CMD->count = count; CMD->indexType = indexType;
	SLOT->indexBuffer = indexBuffer; CMD->indexOffset = offset; CMD->instances = instances; CMD->baseVertex = baseVertex;
	CMD->baseInstance = baseInstance;
}
- (void)drawPatches:(NSUInteger)controlPoints patchStart:(NSUInteger)patchStart patchCount:(NSUInteger)patchCount
   patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer patchIndexBufferOffset:(NSUInteger)patchIndexOffset instanceCount:(NSUInteger)instances
       baseInstance:(NSUInteger)baseInstance tessellationFactorBuffer:(id<MTLBuffer>)factors tessellationFactorBufferOffset:(NSUInteger)factorOffset
tessellationFactorBufferInstanceStride:(NSUInteger)factorStride
{
	CMD->kind = AKM_ICB_DRAW_PATCHES; CMD->patchControlPoints = controlPoints; CMD->start = patchStart; CMD->count = patchCount;
	SLOT->patchIndexBuffer = patchIndexBuffer; CMD->patchIndexOffset = patchIndexOffset; CMD->instances = instances;
	CMD->baseInstance = baseInstance; SLOT->tessFactorBuffer = factors; CMD->tessFactorOffset = factorOffset;
	CMD->tessFactorStride = factorStride;
}
- (void)drawIndexedPatches:(NSUInteger)controlPoints patchStart:(NSUInteger)patchStart patchCount:(NSUInteger)patchCount
	  patchIndexBuffer:(id<MTLBuffer>)patchIndexBuffer patchIndexBufferOffset:(NSUInteger)patchIndexOffset
   controlPointIndexBuffer:(id<MTLBuffer>)controlPointIndexBuffer controlPointIndexBufferOffset:(NSUInteger)controlPointIndexOffset
	     instanceCount:(NSUInteger)instances baseInstance:(NSUInteger)baseInstance tessellationFactorBuffer:(id<MTLBuffer>)factors
tessellationFactorBufferOffset:(NSUInteger)factorOffset tessellationFactorBufferInstanceStride:(NSUInteger)factorStride
{
	[self drawPatches:controlPoints patchStart:patchStart patchCount:patchCount patchIndexBuffer:patchIndexBuffer
	    patchIndexBufferOffset:patchIndexOffset instanceCount:instances baseInstance:baseInstance tessellationFactorBuffer:factors
	    tessellationFactorBufferOffset:factorOffset tessellationFactorBufferInstanceStride:factorStride];
	CMD->kind = AKM_ICB_DRAW_INDEXED_PATCHES;
	SLOT->indexBuffer = controlPointIndexBuffer;
	CMD->indexOffset = controlPointIndexOffset;
}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)state { SLOT->depthStencil = state; }
- (void)setDepthBias:(float)bias slopeScale:(float)slope clamp:(float)clamp
{
	CMD->hasDepthBias = YES; CMD->bias[0] = bias; CMD->bias[1] = slope; CMD->bias[2] = clamp;
}
- (void)setDepthClipMode:(MTLDepthClipMode)mode { CMD->hasClip = YES; CMD->clip = mode; }
- (void)setCullMode:(MTLCullMode)mode { CMD->hasCull = YES; CMD->cull = mode; }
- (void)setFrontFacingWinding:(MTLWinding)winding { CMD->hasWinding = YES; CMD->winding = winding; }
- (void)setTriangleFillMode:(MTLTriangleFillMode)mode { CMD->hasFill = YES; CMD->fill = mode; }
- (void)setObjectThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index { (void)length; (void)index; }
- (void)setObjectBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index { (void)buffer; (void)offset; (void)index; }
- (void)setMeshBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index { (void)buffer; (void)offset; (void)index; }
- (void)drawMeshThreadgroups:(MTLSize)groups threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m
{
	(void)groups; (void)o; (void)m;
	akios_say("refused: a mesh draw in an indirect command buffer (no mesh stages here); the command is left empty\n");
}
- (void)drawMeshThreads:(MTLSize)threads threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m
{
	[self drawMeshThreadgroups:threads threadsPerObjectThreadgroup:o threadsPerMeshThreadgroup:m];
}
- (void)setBarrier { CMD->barrier = YES; }
- (void)clearBarrier { CMD->barrier = NO; }
- (void)reset
{
	memset(CMD, 0, sizeof(*CMD));
	_icb->_slots[_index] = [AkiosMaliICBSlot new];
}

/* ---- compute ---- */
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state { SLOT->pipeline = state; }
- (void)setKernelBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
	if (akm_icb_index_ok(index, "kernel buffer")) { SLOT->buffers[0][index] = buffer; CMD->offsets[0][index] = offset; }
}
- (void)setKernelBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index
{
	if (akm_icb_index_ok(index, "kernel buffer")) {
		SLOT->buffers[0][index] = buffer; CMD->offsets[0][index] = offset; CMD->strides[0][index] = stride;
	}
}
- (void)concurrentDispatchThreadgroups:(MTLSize)groups threadsPerThreadgroup:(MTLSize)threads
{
	CMD->kind = AKM_ICB_DISPATCH_GROUPS; CMD->grid = groups; CMD->group = threads;
}
- (void)concurrentDispatchThreads:(MTLSize)grid threadsPerThreadgroup:(MTLSize)threads
{
	CMD->kind = AKM_ICB_DISPATCH_THREADS; CMD->grid = grid; CMD->group = threads;
}
- (void)setImageblockWidth:(NSUInteger)width height:(NSUInteger)height { (void)width; (void)height; }
- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index
{
	if (akm_icb_index_ok(index, "threadgroup memory")) { CMD->threadgroupMemory[index] = length; }
}
- (void)setStageInRegion:(MTLRegion)region
{
	(void)region;
	akios_say("refused: a stage-in region in an indirect compute command (no compute stage_in here)\n");
}

@end

/* ---- the device makes them; the encoders replay them ---- */

@implementation AkiosMaliDevice (Indirect)

- (id)newIndirectCommandBufferWithDescriptor:(MTLIndirectCommandBufferDescriptor *)descriptor maxCount:(NSUInteger)count
    options:(MTLResourceOptions)options
{
	if (descriptor == nil || count == 0 || count > (1u << 20)) {
		akios_say("refused: an indirect command buffer of %lu commands%s\n", (unsigned long)count, descriptor ? "" : " (no descriptor)");
		return nil;
	}
	const MTLIndirectCommandType mesh = (MTLIndirectCommandType)((1 << 7) | (1 << 8));   /* DrawMeshThreadgroups / DrawMeshThreads */
	if ([descriptor commandTypes] & mesh) {
		akios_say("refused: an indirect command buffer for mesh draws (types %#lx): no mesh stages here\n",
			  (unsigned long)[descriptor commandTypes]);
		return nil;
	}
	return [[AkiosMaliIndirectCommandBuffer alloc] initWithDevice:(id<MTLDevice>)self descriptor:descriptor count:count options:options];
}

- (id<MTLIndirectCommandBuffer>)newIndirectCommandBufferWithDescriptor:(MTLIndirectCommandBufferDescriptor *)descriptor
    maxCommandCount:(NSUInteger)count options:(MTLResourceOptions)options
{
	return [self newIndirectCommandBufferWithDescriptor:descriptor maxCount:count options:options];
}

@end

/* the commands of RANGE, replayed through ENCODER (a render or a compute encoder of ours) */
void
akios_icb_replay(id encoder, id icbObject, NSRange range, BOOL render)
{
	if (![icbObject isKindOfClass:[AkiosMaliIndirectCommandBuffer class]]) {
		akios_say("refused: executeCommandsInBuffer: with an indirect command buffer not of this device\n");
		return;
	}
	AkiosMaliIndirectCommandBuffer *icb = icbObject;
	MTLIndirectCommandBufferDescriptor *d = icb->_descriptor;
	const BOOL ownPipeline = ![d inheritPipelineState], ownBuffers = ![d inheritBuffers];

	for (NSUInteger i = range.location; i < NSMaxRange(range) && i < icb->_count; i++) {
		const struct akm_icb_command *c = &icb->_commands[i];
		AkiosMaliICBSlot *s = icb->_slots[i];

		if (c->kind == AKM_ICB_NONE) {
			continue;
		}
		if (render) {
			id<MTLRenderCommandEncoder> e = encoder;
			if (ownPipeline && s->pipeline != nil) {
				[e setRenderPipelineState:s->pipeline];
			}
			if (ownBuffers) {
				for (unsigned b = 0; b < AKM_ICB_BUFFERS && b < MAX([d maxVertexBufferBindCount], 1u); b++) {
					if (s->buffers[0][b] != nil) {
						[e setVertexBuffer:s->buffers[0][b] offset:c->offsets[0][b] atIndex:b];
					}
				}
				for (unsigned b = 0; b < AKM_ICB_BUFFERS && b < MAX([d maxFragmentBufferBindCount], 1u); b++) {
					if (s->buffers[1][b] != nil) {
						[e setFragmentBuffer:s->buffers[1][b] offset:c->offsets[1][b] atIndex:b];
					}
				}
			}
			if (s->depthStencil != nil) [e setDepthStencilState:s->depthStencil];
			if (c->hasCull) [e setCullMode:c->cull];
			if (c->hasWinding) [e setFrontFacingWinding:c->winding];
			if (c->hasFill) [e setTriangleFillMode:c->fill];
			if (c->hasClip) [e setDepthClipMode:c->clip];
			if (c->hasDepthBias) [e setDepthBias:c->bias[0] slopeScale:c->bias[1] clamp:c->bias[2]];
			switch (c->kind) {
			case AKM_ICB_DRAW:
				[e drawPrimitives:c->primitive vertexStart:c->start vertexCount:c->count instanceCount:c->instances
				     baseInstance:c->baseInstance];
				break;
			case AKM_ICB_DRAW_INDEXED:
				[e drawIndexedPrimitives:c->primitive indexCount:c->count indexType:c->indexType indexBuffer:s->indexBuffer
				       indexBufferOffset:c->indexOffset instanceCount:c->instances baseVertex:c->baseVertex
					    baseInstance:c->baseInstance];
				break;
			case AKM_ICB_DRAW_PATCHES:
			case AKM_ICB_DRAW_INDEXED_PATCHES:
				[e setTessellationFactorBuffer:s->tessFactorBuffer offset:c->tessFactorOffset instanceStride:c->tessFactorStride];
				if (c->kind == AKM_ICB_DRAW_PATCHES) {
					[e drawPatches:c->patchControlPoints patchStart:c->start patchCount:c->count patchIndexBuffer:s->patchIndexBuffer
					    patchIndexBufferOffset:c->patchIndexOffset instanceCount:c->instances baseInstance:c->baseInstance];
				} else {
					[e drawIndexedPatches:c->patchControlPoints patchStart:c->start patchCount:c->count
					     patchIndexBuffer:s->patchIndexBuffer patchIndexBufferOffset:c->patchIndexOffset
					     controlPointIndexBuffer:s->indexBuffer controlPointIndexBufferOffset:c->indexOffset
					     instanceCount:c->instances baseInstance:c->baseInstance];
				}
				break;
			default:
				akios_say("refused: a compute command replayed in a render encoder (indirect command %lu)\n", (unsigned long)i);
				break;
			}
		} else {
			id<MTLComputeCommandEncoder> e = encoder;
			if (ownPipeline && s->pipeline != nil) {
				[e setComputePipelineState:s->pipeline];
			}
			if (ownBuffers) {
				for (unsigned b = 0; b < AKM_ICB_BUFFERS && b < MAX([d maxKernelBufferBindCount], 1u); b++) {
					if (s->buffers[0][b] != nil) {
						[e setBuffer:s->buffers[0][b] offset:c->offsets[0][b] atIndex:b];
					}
				}
			}
			for (unsigned b = 0; b < AKM_ICB_BUFFERS; b++) {
				if (c->threadgroupMemory[b] != 0) {
					[e setThreadgroupMemoryLength:c->threadgroupMemory[b] atIndex:b];
				}
			}
			if (c->kind == AKM_ICB_DISPATCH_GROUPS) {
				[e dispatchThreadgroups:c->grid threadsPerThreadgroup:c->group];
			} else if (c->kind == AKM_ICB_DISPATCH_THREADS) {
				[e dispatchThreads:c->grid threadsPerThreadgroup:c->group];
			} else {
				akios_say("refused: a render command replayed in a compute encoder (indirect command %lu)\n", (unsigned long)i);
			}
		}
	}
}

/* ---- blit encoder operations on ICBs (processor-side here) ---- */
void
akios_icb_reset(id icbObject, NSRange range)
{
	if ([icbObject isKindOfClass:[AkiosMaliIndirectCommandBuffer class]]) {
		[(AkiosMaliIndirectCommandBuffer *)icbObject resetWithRange:range];
	}
}

void
akios_icb_copy(id fromObject, NSRange range, id toObject, NSUInteger at)
{
	if (![fromObject isKindOfClass:[AkiosMaliIndirectCommandBuffer class]] || ![toObject isKindOfClass:[AkiosMaliIndirectCommandBuffer class]]) {
		return;
	}
	AkiosMaliIndirectCommandBuffer *from = fromObject, *to = toObject;
	for (NSUInteger i = 0; i < range.length && range.location + i < from->_count && at + i < to->_count; i++) {
		to->_commands[at + i] = from->_commands[range.location + i];
		AkiosMaliICBSlot *src = from->_slots[range.location + i], *dst = [AkiosMaliICBSlot new];
		dst->pipeline = src->pipeline; dst->depthStencil = src->depthStencil; dst->indexBuffer = src->indexBuffer;
		dst->patchIndexBuffer = src->patchIndexBuffer; dst->tessFactorBuffer = src->tessFactorBuffer;
		for (int k = 0; k < 3; k++) for (int b = 0; b < AKM_ICB_BUFFERS; b++) dst->buffers[k][b] = src->buffers[k][b];
		to->_slots[at + i] = dst;
	}
}
