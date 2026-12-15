//
//  VibeListeningBiquad.h
//  vibe-libs
//
//  The RBJ cookbook's biquads. The response math uses them, and a stage must,
//  so the curve an editor draws is the one that plays.
//

#import "VibeListeningSettings.h"
#include <math.h>

typedef struct {
    double b0, b1, b2, a1, a2;  // normalized, so a0 is 1
} VibeListeningBiquad;

enum { kVibeEQMaxSections = 4, kVibeEQMaxFilters = kVibeListeningMaxBands * kVibeEQMaxSections };

static inline NSUInteger VibeEQSectionCount(VibeEQBand *band) {
    return (NSUInteger)band.slopeDBPerOctave / 12;
}

// Cascade Butterworth pole pairs, lowest Q first. Their gains at the
// cutoff multiply to 1/sqrt(2). Scale one pair so the product is the
// user's Q, keeping the graph handle at the cutoff gain for every slope.
static inline double VibeEQSectionQ(VibeEQBand *band, NSUInteger section, NSUInteger count) {
    if (count == 1) return band.q;
    double q = 0.5 / cos(M_PI * (2 * section + 1) / (4 * count));
    return section == 0 ? q * M_SQRT2 * band.q : q;
}

// A band's center is held under 0.48 of the rate, so a high band at a low rate
// stays a filter.
static inline VibeListeningBiquad VibeListeningBiquadMake(VibeEQBandType type, double frequency, double gainDB,
                                                          double q, double sampleRate) {
    double f0 = fmin(frequency, 0.48 * sampleRate);
    double w0 = 2.0 * M_PI * f0 / sampleRate;
    double cw = cos(w0);
    double alpha = sin(w0) / (2.0 * q);
    double A = pow(10.0, gainDB / 40.0);
    double sqrtA2alpha = 2.0 * sqrt(A) * alpha;
    double b0, b1, b2, a0, a1, a2;
    switch (type) {
        case VibeEQBandTypeLowShelf:
            b0 = A * ((A + 1) - (A - 1) * cw + sqrtA2alpha);
            b1 = 2 * A * ((A - 1) - (A + 1) * cw);
            b2 = A * ((A + 1) - (A - 1) * cw - sqrtA2alpha);
            a0 = (A + 1) + (A - 1) * cw + sqrtA2alpha;
            a1 = -2 * ((A - 1) + (A + 1) * cw);
            a2 = (A + 1) + (A - 1) * cw - sqrtA2alpha;
            break;
        case VibeEQBandTypeHighShelf:
            b0 = A * ((A + 1) + (A - 1) * cw + sqrtA2alpha);
            b1 = -2 * A * ((A - 1) + (A + 1) * cw);
            b2 = A * ((A + 1) + (A - 1) * cw - sqrtA2alpha);
            a0 = (A + 1) - (A - 1) * cw + sqrtA2alpha;
            a1 = 2 * ((A - 1) - (A + 1) * cw);
            a2 = (A + 1) - (A - 1) * cw - sqrtA2alpha;
            break;
        case VibeEQBandTypeLowPass:
            b0 = (1 - cw) / 2;
            b1 = 1 - cw;
            b2 = (1 - cw) / 2;
            a0 = 1 + alpha;
            a1 = -2 * cw;
            a2 = 1 - alpha;
            break;
        case VibeEQBandTypeHighPass:
            b0 = (1 + cw) / 2;
            b1 = -(1 + cw);
            b2 = (1 + cw) / 2;
            a0 = 1 + alpha;
            a1 = -2 * cw;
            a2 = 1 - alpha;
            break;
        case VibeEQBandTypePeak:
        default:
            b0 = 1 + alpha * A;
            b1 = -2 * cw;
            b2 = 1 - alpha * A;
            a0 = 1 + alpha / A;
            a1 = -2 * cw;
            a2 = 1 - alpha / A;
            break;
    }
    return (VibeListeningBiquad){b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0};
}

// A bell whose upper skirt reaches the analog bell's gain at Nyquist.
// Write p = sin²(w/2). Factor the two power curves
// (p - p0)² + g p (c (1 - p) + b p), with reciprocal g. Their ratio
// fixes DC and the center. b sets Nyquist, c sets the curvature at center.
// Positive square roots put both poles and zeros inside the unit circle.
static inline VibeListeningBiquad VibeEQFilter(VibeEQBandType type, double hz, double db, double q,
                                              double rate, VibeEQOptions options) {
    if (type == VibeEQBandTypePeak && (options & VibeEQAdaptiveQ)) q *= exp2(fabs(db) / 12);
    if (type != VibeEQBandTypePeak || !(options & VibeEQNaturalTreble))
        return VibeListeningBiquadMake(type, hz, db, q, rate);
    double x = fmin(hz / rate, 0.48) * 2;
    double w = M_PI * x, p = sin(w / 2);
    p *= p;
    double r = 1 - p, b = r * x / (q * (1 - x * x));
    b *= b;
    double width = w * sin(w) / (4 * q);
    double c = fmax(0, (width * width / p - b * p) / r);
    double g = pow(10, db / 20);
    double n = sqrt(r * r + b * g), d = sqrt(r * r + b / g);
    double nk = sqrt(2 * p * (n - r) + c * g), dk = sqrt(2 * p * (d - r) + c / g);
    double a = p + d + dk;
    return (VibeListeningBiquad){(p + n + nk) / a, 2 * (p - n) / a, (p + n - nk) / a,
                                 2 * (p - d) / a, (p + d - dk) / a};
}

static inline NSUInteger VibeEQBandFilters(VibeEQBand *band, double rate, VibeEQOptions options,
                                           VibeListeningBiquad *filters, NSUInteger capacity) {
    NSUInteger count = VibeEQSectionCount(band);
    NSUInteger written = MIN(count, capacity);
    for (NSUInteger i = 0; i < written; i++) {
        filters[i] = VibeEQFilter(band.type, band.frequency, band.gainDB, VibeEQSectionQ(band, i, count), rate, options);
    }
    return written;
}

// Every section sees the same frequency. Combine up to eight powers
// before taking a log. Even eight at the floor (1e-240) fit in a double.
static inline double VibeEQResponseDB(const VibeListeningBiquad *filters, NSUInteger count,
                                      double frequency, double sampleRate) {
    double w = 2.0 * M_PI * frequency / sampleRate;
    double c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w);
    double db = 0;
    for (NSUInteger start = 0; start < count; start += 8) {
        double product = 1;
        NSUInteger end = MIN(start + 8, count);
        for (NSUInteger i = start; i < end; i++) {
            VibeListeningBiquad f = filters[i];
            double nr = f.b0 + f.b1 * c1 + f.b2 * c2, ni = -(f.b1 * s1 + f.b2 * s2);
            double dr = 1.0 + f.a1 * c1 + f.a2 * c2, di = -(f.a1 * s1 + f.a2 * s2);
            product *= fmax((nr * nr + ni * ni) / (dr * dr + di * di), 1e-30);
        }
        db += 10.0 * log10(product);
    }
    return db;
}

static inline double VibeListeningBiquadResponseDB(VibeListeningBiquad f, double frequency, double sampleRate) {
    return VibeEQResponseDB(&f, 1, frequency, sampleRate);
}
