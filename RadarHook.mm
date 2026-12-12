// RadarHook.mm
// Dylib untuk disuntik ke IPA (Sideloadly / ESign / dll). Tanpa Theos, tanpa Substrate:
// hanya memakai ObjC runtime untuk meng-hook MTLRenderCommandEncoder.
//
// Fungsi:
//  1. MODE "discover": mencatat draw call Metal (ukuran texture, viewport, scissor, jumlah vertex)
//     ke  Documents/radar_hook_log.txt  agar draw call radar bisa dikenali.
//  2. MODE "apply": menerapkan aturan dari  Documents/radar_hook.json
//     - "skip"    : draw call yang cocok tidak digambar (mis. mask/cakram bulat radar)
//     - "scissor" : draw call yang cocok dipotong ke persegi panjang tertentu
//  3. "debugSkip": melewati draw call bernomor from..to tiap frame (untuk mencari draw call
//     mask radar dengan cara bisect).
//
// Catatan: belum dikompilasi/diuji oleh penulis. Nama tipe/selector mengikuti Metal API publik.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - Model konfigurasi

@interface RHRule : NSObject
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, copy)   NSString *name;
@property (nonatomic, assign) NSInteger texW;            // -1 = bebas (texture fragment slot 0)
@property (nonatomic, assign) NSInteger texH;
@property (nonatomic, assign) NSInteger count;           // vertexCount / indexCount, -1 = bebas
@property (nonatomic, copy)   NSString *labelContains;   // label pipeline state, nil = bebas
@property (nonatomic, strong) NSArray<NSNumber *> *vpRegion;  // [x0,y0,x1,y1] ternormalisasi, pusat viewport
@property (nonatomic, strong) NSArray<NSNumber *> *scRegion;  // sama, pusat scissor
@property (nonatomic, copy)   NSString *action;          // "skip" | "scissor"
@property (nonatomic, strong) NSArray<NSNumber *> *scissorOut; // [x,y,w,h] ternormalisasi
@end
@implementation RHRule
@end

@interface RHState : NSObject
@property (nonatomic, assign) NSUInteger rtW, rtH;
@property (nonatomic, assign) MTLViewport vp;
@property (nonatomic, assign) MTLScissorRect sc;
@property (nonatomic, assign) BOOL hasSc;
@property (nonatomic, copy)   NSString *pipeLabel;
@property (nonatomic, assign) NSUInteger t0W, t0H;
@property (nonatomic, assign) NSUInteger t0Fmt;
@property (nonatomic, copy)   NSString *t0Label;
@end
@implementation RHState
@end

static RHState *gS;
static NSString *gMode = @"discover";           // "off" | "discover" | "apply"
static NSInteger gLogStart = 900, gLogCount = 2;
static NSInteger gSkipFrom = -1, gSkipTo = -1;
static NSInteger gFrame = 0, gDrawIdx = 0;
static NSMutableArray<RHRule *> *gRules;
static NSMutableString *gLog;

#pragma mark - Util

static NSString *docsPath(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

static void flushLog(void) {
    if (gLog.length == 0) return;
    NSString *p = [docsPath() stringByAppendingPathComponent:@"radar_hook_log.txt"];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
    if (!fh) {
        [[NSData data] writeToFile:p atomically:YES];
        fh = [NSFileHandle fileHandleForWritingAtPath:p];
    }
    [fh seekToEndOfFile];
    [fh writeData:[gLog dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
    [gLog setString:@""];
}

static NSNumber *numOrNil(id v) { return [v isKindOfClass:[NSNumber class]] ? v : nil; }
static NSArray<NSNumber *> *arr4(id v) {
    if (![v isKindOfClass:[NSArray class]] || [(NSArray *)v count] < 4) return nil;
    return v;
}

static void writeDefaultConfig(NSString *path) {
    NSString *json =
    @"{\n"
    @"  \"mode\": \"discover\",\n"
    @"  \"logFrameStart\": 900,\n"
    @"  \"logFrameCount\": 2,\n"
    @"  \"debugSkip\": { \"from\": -1, \"to\": -1 },\n"
    @"  \"rules\": [\n"
    @"    {\n"
    @"      \"name\": \"contoh: sembunyikan mask radar bulat\",\n"
    @"      \"enabled\": false,\n"
    @"      \"texW\": 256, \"texH\": 256,\n"
    @"      \"count\": -1,\n"
    @"      \"vpRegion\": [0.0, 0.5, 0.4, 1.0],\n"
    @"      \"action\": \"skip\"\n"
    @"    }\n"
    @"  ]\n"
    @"}\n";
    [json writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void loadConfig(void) {
    gRules = [NSMutableArray array];
    NSString *path = [docsPath() stringByAppendingPathComponent:@"radar_hook.json"];
    NSData *d = [NSData dataWithContentsOfFile:path];
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![j isKindOfClass:[NSDictionary class]]) {
        writeDefaultConfig(path);
        return;
    }
    NSDictionary *cfg = j;
    if ([cfg[@"mode"] isKindOfClass:[NSString class]]) gMode = cfg[@"mode"];
    if (numOrNil(cfg[@"logFrameStart"])) gLogStart = [numOrNil(cfg[@"logFrameStart"]) integerValue];
    if (numOrNil(cfg[@"logFrameCount"])) gLogCount = [numOrNil(cfg[@"logFrameCount"]) integerValue];
    NSDictionary *ds = [cfg[@"debugSkip"] isKindOfClass:[NSDictionary class]] ? cfg[@"debugSkip"] : nil;
    if (ds) {
        gSkipFrom = numOrNil(ds[@"from"]) ? [numOrNil(ds[@"from"]) integerValue] : -1;
        gSkipTo   = numOrNil(ds[@"to"])   ? [numOrNil(ds[@"to"]) integerValue]   : -1;
    }
    NSArray *rules = [cfg[@"rules"] isKindOfClass:[NSArray class]] ? cfg[@"rules"] : @[];
    for (id o in rules) {
        if (![o isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *rd = o;
        RHRule *r = [RHRule new];
        r.enabled = numOrNil(rd[@"enabled"]) ? [numOrNil(rd[@"enabled"]) boolValue] : YES;
        r.name = [rd[@"name"] isKindOfClass:[NSString class]] ? rd[@"name"] : @"rule";
        r.texW = numOrNil(rd[@"texW"]) ? [numOrNil(rd[@"texW"]) integerValue] : -1;
        r.texH = numOrNil(rd[@"texH"]) ? [numOrNil(rd[@"texH"]) integerValue] : -1;
        r.count = numOrNil(rd[@"count"]) ? [numOrNil(rd[@"count"]) integerValue] : -1;
        r.labelContains = [rd[@"labelContains"] isKindOfClass:[NSString class]] ? rd[@"labelContains"] : nil;
        r.vpRegion = arr4(rd[@"vpRegion"]);
        r.scRegion = arr4(rd[@"scRegion"]);
        r.action = [rd[@"action"] isKindOfClass:[NSString class]] ? rd[@"action"] : @"skip";
        r.scissorOut = arr4(rd[@"scissor"]);
        [gRules addObject:r];
    }
}

#pragma mark - Aturan

// dideklarasikan di sini karena dipakai oleh decide() sebelum blok hook
static void (*o_setSC)(id, SEL, MTLScissorRect);

static BOOL inRegion(NSArray<NSNumber *> *r, double cx, double cy, double W, double H) {
    if (!r || W <= 0 || H <= 0) return NO;
    double nx = cx / W, ny = cy / H;
    return nx >= r[0].doubleValue && nx <= r[2].doubleValue &&
           ny >= r[1].doubleValue && ny <= r[3].doubleValue;
}

static BOOL ruleMatches(RHRule *r, NSUInteger count) {
    RHState *s = gS;
    if (!r.enabled) return NO;
    if (r.texW >= 0 && (NSInteger)s.t0W != r.texW) return NO;
    if (r.texH >= 0 && (NSInteger)s.t0H != r.texH) return NO;
    if (r.count >= 0 && (NSInteger)count != r.count) return NO;
    if (r.labelContains.length) {
        if (!s.pipeLabel) return NO;
        if ([s.pipeLabel rangeOfString:r.labelContains].location == NSNotFound) return NO;
    }
    if (r.vpRegion) {
        MTLViewport v = s.vp;
        if (!inRegion(r.vpRegion, v.originX + v.width / 2, v.originY + v.height / 2, s.rtW, s.rtH)) return NO;
    }
    if (r.scRegion) {
        if (!s.hasSc) return NO;
        MTLScissorRect c = s.sc;
        if (!inRegion(r.scRegion, c.x + c.width / 2.0, c.y + c.height / 2.0, s.rtW, s.rtH)) return NO;
    }
    return YES;
}

static void logDraw(NSString *kind, NSUInteger count, NSInteger idx) {
    RHState *s = gS;
    MTLViewport v = s.vp;
    NSString *sc = s.hasSc
        ? [NSString stringWithFormat:@"(%lu,%lu %lux%lu)", (unsigned long)s.sc.x, (unsigned long)s.sc.y,
           (unsigned long)s.sc.width, (unsigned long)s.sc.height]
        : @"-";
    [gLog appendFormat:@"[f=%ld d=%ld] %@ cnt=%lu vp=(%.0f,%.0f %.0fx%.0f) sc=%@ pipe=%@ tex0=%lux%lu fmt=%lu tl=%@ rt=%lux%lu\n",
        (long)gFrame, (long)idx, kind, (unsigned long)count,
        v.originX, v.originY, v.width, v.height, sc,
        s.pipeLabel ?: @"-", (unsigned long)s.t0W, (unsigned long)s.t0H, (unsigned long)s.t0Fmt,
        s.t0Label ?: @"-", (unsigned long)s.rtW, (unsigned long)s.rtH];
}

// 0 = gambar normal, 1 = lewati, 2 = gambar dengan scissor *out
static int decide(NSString *kind, NSUInteger count, MTLScissorRect *out) {
    NSInteger idx = gDrawIdx++;
    if (gLogCount > 0 && gFrame >= gLogStart && gFrame < gLogStart + gLogCount) {
        logDraw(kind, count, idx);
    }
    if (gSkipFrom >= 0 && gSkipTo >= gSkipFrom && idx >= gSkipFrom && idx <= gSkipTo) return 1;
    if (![gMode isEqualToString:@"apply"]) return 0;

    for (RHRule *r in gRules) {
        if (!ruleMatches(r, count)) continue;
        if ([r.action isEqualToString:@"skip"]) return 1;
        if ([r.action isEqualToString:@"scissor"] && r.scissorOut && o_setSC && gS.rtW > 0 && gS.rtH > 0) {
            double W = (double)gS.rtW, H = (double)gS.rtH;
            double x = MAX(0.0, r.scissorOut[0].doubleValue) * W;
            double y = MAX(0.0, r.scissorOut[1].doubleValue) * H;
            double w = MIN(r.scissorOut[2].doubleValue * W, W - x);
            double h = MIN(r.scissorOut[3].doubleValue * H, H - y);
            if (w < 1 || h < 1) return 0;
            out->x = (NSUInteger)x; out->y = (NSUInteger)y;
            out->width = (NSUInteger)w; out->height = (NSUInteger)h;
            return 2;
        }
    }
    return 0;
}

#pragma mark - Hook

static id   (*o_newEnc)(id, SEL, MTLRenderPassDescriptor *);
static void (*o_present)(id, SEL, id);
static void (*o_setPipe)(id, SEL, id);
static void (*o_setVP)(id, SEL, MTLViewport);
static void (*o_setFTex)(id, SEL, id, NSUInteger);
static void (*o_draw1)(id, SEL, MTLPrimitiveType, NSUInteger, NSUInteger);
static void (*o_draw2)(id, SEL, MTLPrimitiveType, NSUInteger, NSUInteger, NSUInteger);
static void (*o_drawI1)(id, SEL, MTLPrimitiveType, NSUInteger, MTLIndexType, id, NSUInteger);
static void (*o_drawI2)(id, SEL, MTLPrimitiveType, NSUInteger, MTLIndexType, id, NSUInteger, NSUInteger);

static id h_newEnc(id self, SEL _cmd, MTLRenderPassDescriptor *d) {
    id enc = o_newEnc(self, _cmd, d);
    id<MTLTexture> t = d.colorAttachments[0].texture;
    if (t) { gS.rtW = t.width; gS.rtH = t.height; }
    gS.hasSc = NO;
    gS.pipeLabel = nil;
    gS.t0W = gS.t0H = gS.t0Fmt = 0;
    gS.t0Label = nil;
    MTLViewport z = {0, 0, 0, 0, 0, 1};
    gS.vp = z;
    return enc;
}

static void h_present(id self, SEL _cmd, id drawable) {
    gFrame++;
    gDrawIdx = 0;
    if (gLog.length > 0) flushLog();
    o_present(self, _cmd, drawable);
}

static void h_setPipe(id self, SEL _cmd, id st) {
    gS.pipeLabel = [st respondsToSelector:@selector(label)] ? [st label] : nil;
    o_setPipe(self, _cmd, st);
}

static void h_setVP(id self, SEL _cmd, MTLViewport vp) {
    gS.vp = vp;
    o_setVP(self, _cmd, vp);
}

static void h_setSC(id self, SEL _cmd, MTLScissorRect sc) {
    gS.sc = sc;
    gS.hasSc = YES;
    o_setSC(self, _cmd, sc);
}

static void h_setFTex(id self, SEL _cmd, id tex, NSUInteger idx) {
    if (idx == 0) {
        id<MTLTexture> t = tex;
        gS.t0W = t ? t.width : 0;
        gS.t0H = t ? t.height : 0;
        gS.t0Fmt = t ? (NSUInteger)t.pixelFormat : 0;
        gS.t0Label = t ? t.label : nil;
    }
    o_setFTex(self, _cmd, tex, idx);
}

static void applySc(id enc, MTLScissorRect r) {
    if (o_setSC) o_setSC(enc, @selector(setScissorRect:), r);
}
static void restoreSc(id enc) {
    if (!o_setSC) return;
    MTLScissorRect full = { 0, 0, gS.rtW, gS.rtH };
    o_setSC(enc, @selector(setScissorRect:), gS.hasSc ? gS.sc : full);
}

static void h_draw1(id self, SEL _cmd, MTLPrimitiveType t, NSUInteger vs, NSUInteger vc) {
    MTLScissorRect sc; int a = decide(@"draw", vc, &sc);
    if (a == 1) return;
    if (a == 2) applySc(self, sc);
    o_draw1(self, _cmd, t, vs, vc);
    if (a == 2) restoreSc(self);
}

static void h_draw2(id self, SEL _cmd, MTLPrimitiveType t, NSUInteger vs, NSUInteger vc, NSUInteger ic) {
    MTLScissorRect sc; int a = decide(@"drawInst", vc, &sc);
    if (a == 1) return;
    if (a == 2) applySc(self, sc);
    o_draw2(self, _cmd, t, vs, vc, ic);
    if (a == 2) restoreSc(self);
}

static void h_drawI1(id self, SEL _cmd, MTLPrimitiveType t, NSUInteger ic, MTLIndexType it, id buf, NSUInteger off) {
    MTLScissorRect sc; int a = decide(@"drawIdx", ic, &sc);
    if (a == 1) return;
    if (a == 2) applySc(self, sc);
    o_drawI1(self, _cmd, t, ic, it, buf, off);
    if (a == 2) restoreSc(self);
}

static void h_drawI2(id self, SEL _cmd, MTLPrimitiveType t, NSUInteger ic, MTLIndexType it, id buf, NSUInteger off, NSUInteger inst) {
    MTLScissorRect sc; int a = decide(@"drawIdxInst", ic, &sc);
    if (a == 1) return;
    if (a == 2) applySc(self, sc);
    o_drawI2(self, _cmd, t, ic, it, buf, off, inst);
    if (a == 2) restoreSc(self);
}

#define RH_HOOK(cls, selName, hook, orig)                                          \
    do {                                                                           \
        Method _m = class_getInstanceMethod((cls), sel_registerName(selName));     \
        if (_m) {                                                                  \
            *(void **)&(orig) = (void *)method_getImplementation(_m);              \
            method_setImplementation(_m, (IMP)(hook));                             \
        }                                                                          \
    } while (0)

// Kelas encoder/command buffer Metal bersifat privat (mis. AGX...), jadi kelas konkretnya
// diambil dengan membuat satu encoder percobaan, lalu method-nya di-hook.
static void installHooks(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) return;
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];

        MTLTextureDescriptor *td =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:8 height:8 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> tex = [dev newTextureWithDescriptor:td];

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = tex;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionDontCare;

        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        Class encC = object_getClass(enc);
        Class cbC  = object_getClass(cb);
        [enc endEncoding];
        [cb commit];

        RH_HOOK(cbC, "renderCommandEncoderWithDescriptor:", h_newEnc, o_newEnc);
        RH_HOOK(cbC, "presentDrawable:", h_present, o_present);

        RH_HOOK(encC, "setRenderPipelineState:", h_setPipe, o_setPipe);
        RH_HOOK(encC, "setViewport:", h_setVP, o_setVP);
        RH_HOOK(encC, "setScissorRect:", h_setSC, o_setSC);
        RH_HOOK(encC, "setFragmentTexture:atIndex:", h_setFTex, o_setFTex);
        RH_HOOK(encC, "drawPrimitives:vertexStart:vertexCount:", h_draw1, o_draw1);
        RH_HOOK(encC, "drawPrimitives:vertexStart:vertexCount:instanceCount:", h_draw2, o_draw2);
        RH_HOOK(encC, "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:",
                h_drawI1, o_drawI1);
        RH_HOOK(encC, "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:instanceCount:",
                h_drawI2, o_drawI2);
    }
}

__attribute__((constructor))
static void rh_init(void) {
    gS = [RHState new];
    gLog = [NSMutableString string];
    loadConfig();
    if ([gMode isEqualToString:@"off"]) return;
    installHooks();
}
