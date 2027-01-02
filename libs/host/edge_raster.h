#ifndef TELE_EDGE_RASTER_H
#define TELE_EDGE_RASTER_H
#include <stdint.h>
#include <math.h>

// Premultiplied ARGB. Coordinates always run top to bottom or left to right.
static inline unsigned tele_order(unsigned x, unsigned y, unsigned n) {
    unsigned v = 0;
    for (; n > 1; n >>= 1, x >>= 1, y >>= 1)
        v = v * 4 + (((x ^ y) & 1) << 1) + (y & 1);
    return v;
}

static inline uint32_t tele_ink(double a, double r, double g, double b) {
    a = fmin(1, fmax(0, a));
    return (uint32_t)(255*a+.5) << 24 | (uint32_t)(r*a+.5) << 16 |
           (uint32_t)(g*a+.5) << 8 | (uint32_t)(b*a+.5);
}

static inline void tele_edge_row(uint32_t row[20], unsigned style, int dark, unsigned y,
                                 double length, double position, double intensity, double near) {
    double distance = fabs(2*y+1 - position*length);
    double t = distance / (.15*length);
    double mist = exp(-.5*t*t);
    double gain = intensity * (1 + .35*near);
    for (unsigned x = 0; x < 20; ++x) {
        double r = dark ? 206 : 31, g = dark ? 229 : 62, b = dark ? 250 : 106;
        double a = 0;
        double threshold = (tele_order(x,y,4)+.5)/16;
        switch (style) {
            case 1:
                if (threshold < mist*(1-x/9.0)) a = .88;
                if (!x) a = fmax(a,.10);
                break;
            case 2:
                if (!x && distance <= length*.06) a = 2.4;
                else if (x < 7 && ((x+y)%4+.5)/4 < mist*(1-x/7.0)) a = .72;
                break;
            case 3:
                if (x < 11 && !((x+y)&1)) a = 1.3*mist*(1-x/11.0);
                else if (!x) a = mist*.45;
                break;
            case 4: {
                double bloom = exp(-.5*distance*distance/180);
                if (y%3 == 0 && x < (y%15 ? 2 : 4)) a = .21+mist*.58;
                if (threshold < bloom*(1-x/10.0)) a = 1.85;
                break;
            }
            case 5: {
                double u = x/10.0;
                if ((tele_order(x,y,8)+.5)/64 < mist*(1-u)) a = 1.1;
                r = dark ? 164+30*u : 22+58*u;
                g = dark ? 238-43*u : 97-28*u;
                b = dark ? 254 : 154+26*u;
                break;
            }
        }
        row[x] = tele_ink(a*gain,r,g,b);
    }
}
#endif
