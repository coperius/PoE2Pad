#pragma once

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

enum input_request { INPUT_NONE, INPUT_PAD, INPUT_KBM };

// Only new input counts. A held stick or a button release must not undo a mouse switch.
static bool pad_edge(const uint8_t previous[28], const uint8_t current[28], bool held[2]) {
    bool pressed = (current[0] & ~previous[0]) || (current[1] & ~previous[1]);
    float axes[4];
    memcpy(axes, current + 4, sizeof axes);
    for (int i = 0; i < 2; ++i) {
        float x = axes[2*i], y = axes[2*i+1], distance = x*x + y*y;
        if (!held[i] && distance > 0.5f * 0.5f) pressed = held[i] = true;
        if (distance < 0.3f * 0.3f) held[i] = false;
    }
    return pressed;
}

// AppKit delivers a mouse movement as a series of small deltas.
static bool mouse_motion(double dx, double dy, double now) {
    static double start, x, y;
    if (now - start > 0.12 || now < start) {
        x = y = 0;
        start = now;
    }
    x += dx;
    y += dy;
    if (x*x + y*y < 100) return false;
    x = y = 0;
    start = now;
    return true;
}

static bool should_switch(enum input_request request, bool on_pad, bool enabled, bool single_player,
                          bool focused, bool settled, bool blocked, double elapsed) {
    return request == (on_pad ? INPUT_KBM : INPUT_PAD) && enabled && single_player &&
           focused && settled && !blocked && elapsed >= 0.4;
}
