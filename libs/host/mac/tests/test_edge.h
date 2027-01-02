extern CGImageRef teleEdgeImage(unsigned, unsigned, CGFloat, BOOL, float, float, float);

static void testEdgeRaster(uint32_t host, TeleMacHost *h) {
    assert(h->ui.edge_style == 1);
    for (unsigned style = 0; style <= 5; ++style) {
        assert(!tele_host_ui_set_edge_style(host, style) && h->ui.edge_style == style);
        for (unsigned edge = 0; edge < 4; ++edge) for (int dark = 0; dark < 2; ++dark) {
            CGImageRef img = teleEdgeImage(style, edge, 1120, dark, .28f, .25f, .85f);
            if (!style) { assert(!img); continue; }
            size_t width = edge < 2 ? 20 : 560;
            assert(img && CGImageGetWidth(img) == width && CGImageGetHeight(img) == 11200/width);
            CFDataRef bytes = CGDataProviderCopyData(CGImageGetDataProvider(img));
            const uint32_t *pixels = (const uint32_t *)CFDataGetBytePtr(bytes);
            unsigned near = 0, far = 0;
            for (int i = 0; i < 560; ++i) for (unsigned j = 0; j < 20; ++j) {
                unsigned d = edge & 1 ? 19-j : j;
                unsigned alpha = pixels[edge < 2 ? i*width+d : d*width+i] >> 24;
                if (j >= 11) assert(!alpha);
                if (abs(i-140) < 35) near += alpha;
                if (abs(i-420) < 35) far += alpha;
            }
            assert(near > far);
            CFRelease(bytes);
            CGImageRelease(img);
        }
    }
    assert(tele_host_ui_set_edge_style(host,6) == BAD && h->ui.edge_style == 5);
    assert(tele_host_ui_set_edge_style(0,1) == BAD);
}
