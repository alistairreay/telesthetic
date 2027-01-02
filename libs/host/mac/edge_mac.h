#import "../edge_raster.h"

CGImageRef teleEdgeImage(unsigned style, unsigned edge, CGFloat length, BOOL dark,
                                float intensity, float pos, float proximity) {
    if (!style || style > 5 || edge > 3 || !isfinite(length) || length < 1 || length > 65536) return NULL;
    size_t n = ceil(length/2), width = edge < 2 ? 20 : n, height = edge < 2 ? n : 20;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!space) return NULL;
    CGContextRef ctx = CGBitmapContextCreate(NULL,width,height,8,width*4,space,
                                              kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
    CGColorSpaceRelease(space);
    if (!ctx) return NULL;
    uint32_t *pixels = CGBitmapContextGetData(ctx);
    for (unsigned y = 0; y < n; ++y) {
        uint32_t row[20];
        tele_edge_row(row,style,dark,y,length,pos,intensity,proximity);
        for (unsigned x = 0; x < 20; ++x) {
            unsigned depth = edge & 1 ? 19-x : x;
            pixels[edge < 2 ? y*width+depth : depth*width+y] = row[x];
        }
    }
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return image;
}

static void paintEdge(TeleLight *panel, unsigned edge, unsigned style, float intensity,
                      float pos, float proximity, CGFloat scale) {
    BOOL vertical = edge < 2;
    CGFloat length = vertical ? panel.frame.size.height : panel.frame.size.width;
    BOOL dark = [[panel.effectiveAppearance bestMatchFromAppearancesWithNames:
        @[NSAppearanceNameDarkAqua,NSAppearanceNameAqua]] isEqual:NSAppearanceNameDarkAqua];
    CALayer *layer = panel.contentView.layer;
    CGImageRef image = teleEdgeImage(style,edge,length,dark,intensity,pos,proximity);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (style == 3 && panel.lit && panel.style == style && layer.contents &&
        fabs(pos-panel.pos)*length >= 8 && CACurrentMediaTime()-panel.updated < .065) {
        panel.trail.contents = layer.contents;
        panel.trail.frame = layer.bounds;
        CABasicAnimation *decay = [CABasicAnimation animationWithKeyPath:@"opacity"];
        decay.fromValue = @.45;
        decay.toValue = @0;
        decay.duration = .135;
        [panel.trail addAnimation:decay forKey:@"decay"];
    } else if (style != 3 || !panel.lit) {
        [panel.trail removeAllAnimations];
        panel.trail.contents = nil;
    }
    panel.updated = CACurrentMediaTime();
    panel.style = style;
    panel.pos = pos;
    layer.contents = (__bridge id)image;
    if (image) CGImageRelease(image);

    // Device-pixel highlight independent of the two-point mist lattice.
    CGFloat px = 1 / MAX(1,scale);
    CGFloat span = style == 2 ? length*.12 : style == 5 ? length*.08 : 12;
    CGFloat start = round((pos*length-span*.5)/px)*px;
    span = round(span/px)*px;
    CGFloat inset = style == 2 ? 2 : 0;
    CGFloat depth = edge & 1 ? 40-px-inset : inset;
    panel.spine.frame = vertical ? CGRectMake(depth,length-start-span,px,span)
                                 : CGRectMake(start,40-depth-px,span,px);
    panel.spine.backgroundColor = (style == 2 ? (dark ? NSColor.blackColor : NSColor.whiteColor)
        : dark ? NSColor.whiteColor : [NSColor colorWithSRGBRed:.04 green:.13 blue:.31 alpha:1]).CGColor;
    panel.spine.opacity = fmin(1,intensity*(style == 2 ? 1.4 : 2.7)*(1+.35*proximity));
    [CATransaction commit];
}

static void glow(TeleTray *tray, unsigned style, unsigned edges, float intensity, float pos_norm, float proximity) {
    if (!style) edges = 0;
    // The captured cursor stays anchored on the display the user left.
    // Sample only on entry, avoiding a WindowServer query on each movement.
    NSScreen *screen = nil;
    for (TeleLight *light in tray.lights.allValues) {
        if (light.lit && light.screen) { screen = light.screen; break; }
    }
    if (!screen && edges) {
        NSPoint anchor = NSEvent.mouseLocation;
        for (NSScreen *candidate in NSScreen.screens) {
            if (NSPointInRect(anchor,candidate.frame)) { screen = candidate; break; }
        }
        if (!screen) screen = NSScreen.screens.firstObject;
    }
    NSRect r = screen.frame;
    if (NSIsEmptyRect(r)) edges = 0;
    NSRect strips[] = {NSMakeRect(NSMinX(r), NSMinY(r), 40, NSHeight(r)), NSMakeRect(NSMaxX(r) - 40, NSMinY(r), 40, NSHeight(r)),
                       NSMakeRect(NSMinX(r), NSMaxY(r) - 40, NSWidth(r), 40), NSMakeRect(NSMinX(r), NSMinY(r), NSWidth(r), 40)};
    for (unsigned i = 0; i < 4; i++) {
        BOOL on = (edges & (1u << i)) != 0;
        TeleLight *panel = tray.lights[@(i)];
        if (!on && !panel.lit) continue;
        if (!panel) {
            panel = [[TeleLight alloc] initWithContentRect:strips[i]
                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
            panel.opaque = panel.hasShadow = panel.hidesOnDeactivate = NO;
            panel.backgroundColor = NSColor.clearColor; panel.ignoresMouseEvents = YES; panel.level = NSStatusWindowLevel;
            panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
                NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorFullScreenAuxiliary;
            CALayer *layer = [CALayer layer];
            layer.magnificationFilter = layer.minificationFilter = kCAFilterNearest;
            layer.masksToBounds = YES;
            panel.trail = [CALayer layer];
            panel.trail.opacity = 0;
            panel.trail.magnificationFilter = panel.trail.minificationFilter = kCAFilterNearest;
            [layer addSublayer:panel.trail];
            panel.spine = [CALayer layer];
            [layer addSublayer:panel.spine];
            panel.contentView.layer = layer; panel.contentView.wantsLayer = YES; panel.alphaValue = 0;
            tray.lights[@(i)] = panel;
        }
        if (on) {
            if (!NSEqualRects(panel.frame,strips[i])) [panel setFrame:strips[i] display:NO];
            paintEdge(panel,i,style,intensity,pos_norm,proximity,screen.backingScaleFactor);
            if (panel.lit) continue;
            [panel orderFrontRegardless];
        }
        panel.lit = on;
        NSUInteger token = ++panel.generation;
        __weak TeleLight *wp = panel;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
            c.duration = on ? .18 : .22;
            c.timingFunction = [CAMediaTimingFunction functionWithName:on ? kCAMediaTimingFunctionEaseOut : kCAMediaTimingFunctionEaseIn];
            panel.animator.alphaValue = on ? 1 : 0;
        } completionHandler:^{ if (!on && token == wp.generation) [wp orderOut:nil]; }];
    }
}

static void refreshEdges(TeleMacHost *h) {
    if (h->headless) return;
    tele_mac_main(^{
        os_unfair_lock_lock(&h->lock);
        unsigned edges = h->ui.edges, style = h->ui.edge_style;
        float intensity = h->ui.intensity, pos = h->ui.pos_norm, proximity = h->ui.proximity;
        os_unfair_lock_unlock(&h->lock);
        glow(h->ui.controller, style, edges, intensity, pos, proximity);
    });
}

int32_t tele_host_ui_set_edge_style(uint32_t handle, uint32_t style) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (style > 5) return TELE_HOST_ERR_ARG;
    os_unfair_lock_lock(&h->lock);
    BOOL redraw = h->ui.edge_style != style && h->ui.edges;
    h->ui.edge_style = style;
    os_unfair_lock_unlock(&h->lock);
    if (redraw) refreshEdges(h);
    return TELE_HOST_OK;
}

int32_t tele_host_ui_show_edge_glow(uint32_t handle, uint32_t edges, float intensity) {
    return tele_host_ui_show_edge_indicator(handle, edges, intensity, .5f, 0);
}

int32_t tele_host_ui_show_edge_indicator(uint32_t handle, uint32_t edges, float intensity, float pos_norm, float proximity) {
    TELE_HOST_PIN(handle, TELE_HOST_ERR_ARG);
    if (!isfinite(intensity) || !isfinite(pos_norm) || !isfinite(proximity)) return TELE_HOST_ERR_ARG;
    intensity = fminf(1, fmaxf(0, intensity)); edges = intensity > 0 ? edges & 15 : 0;
    os_unfair_lock_lock(&h->lock);
    pos_norm = fminf(1,fmaxf(0,pos_norm));
    proximity = fminf(1,fmaxf(0,proximity));
    if (!edges) intensity = 0;
    BOOL redraw = h->ui.edge_style && (h->ui.edges != edges || h->ui.intensity != intensity ||
        (edges && (h->ui.pos_norm != pos_norm || h->ui.proximity != proximity)));
    h->ui.edges = edges;
    h->ui.intensity = intensity;
    h->ui.pos_norm = pos_norm;
    h->ui.proximity = proximity;
    os_unfair_lock_unlock(&h->lock);
    if (redraw) refreshEdges(h);
    return TELE_HOST_OK;
}
