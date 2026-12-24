#include <stdio.h>
#include "input_switch.h"

static unsigned checks, failures;
#define CHECK(expr) do { ++checks; if (!(expr)) { ++failures; fprintf(stderr, "%d: %s\n", __LINE__, #expr); } } while (0)

typedef struct { bool pad; double last; } play;
static bool try_input(play *s, enum input_request input, double now, bool blocked) {
    if (!should_switch(input, s->pad, true, true, true, true, blocked, now-s->last)) return false;
    s->pad = !s->pad;
    s->last = now;
    return true;
}
static void input_sequence(void) {
    play s = {false, 0};
    CHECK(!try_input(&s, INPUT_NONE, 1, false));
    CHECK(!try_input(&s, INPUT_KBM, 2, false));
    CHECK(!try_input(&s, INPUT_PAD, 3, true));   // chat open
    CHECK(!try_input(&s, INPUT_NONE, 4, false)); // close chat
    CHECK(try_input(&s, INPUT_PAD, 5, false) && s.pad);
    CHECK(!try_input(&s, INPUT_KBM, 5.01, false));
    CHECK(!try_input(&s, INPUT_KBM, 5.399, false));
    CHECK(try_input(&s, INPUT_KBM, 5.45, false) && !s.pad);
    CHECK(!try_input(&s, INPUT_PAD, 5.65, false));
    CHECK(try_input(&s, INPUT_PAD, 7, false) && s.pad);
    CHECK(!try_input(&s, INPUT_PAD, 8, false));
    CHECK(!try_input(&s, INPUT_KBM, 9, true)); // inventory
    CHECK(!try_input(&s, INPUT_NONE, 10, false));
    CHECK(try_input(&s, INPUT_KBM, 11, false) && !s.pad);
}
static void gates(void) {
    for (int i = 0; i < 2; ++i) {
        enum input_request req = i ? INPUT_KBM : INPUT_PAD;
        CHECK(should_switch(req, i, true,true,true,true,false,0.4));
        CHECK(!should_switch(req, i, false,true,true,true,false,10));
        CHECK(!should_switch(req, i, true,false,true,true,false,10));
        CHECK(!should_switch(req, i, true,true,false,true,false,10));
        CHECK(!should_switch(req, i, true,true,true,false,false,10));
        CHECK(!should_switch(req, i, true,true,true,true,true,10));
    }
}
static void pad(void) {
    bool latch[2] = {false};
    uint8_t rest[28] = {0};
    for (int i = 0; i < 16; ++i) {
        uint8_t press[28] = {0};
        press[i/8] = (uint8_t)(1 << (i%8));
        CHECK(pad_edge(rest, press, latch));
        CHECK(!pad_edge(press, press, latch));
        CHECK(!pad_edge(press, rest, latch));
    }
    uint8_t a[28] = {0,4}, ab[28] = {0,12};
    CHECK(pad_edge(a, ab, latch));
    CHECK(!pad_edge(ab, a, latch));
    for (int i = 0; i < 4; ++i) {
        uint8_t weak[28]={0}, strong[28]={0}, held[28]={0};
        float drift = 0.15f, move = i%2 ? -0.8f : 0.8f, settle = move*.95f;
        memcpy(weak+4+4*i, &drift, 4);
        memcpy(strong+4+4*i, &move, 4);
        memcpy(held+4+4*i, &settle, 4);
        CHECK(!pad_edge(rest, weak, latch));
        CHECK(pad_edge(weak, strong, latch));
        CHECK(!pad_edge(strong, held, latch));
        CHECK(!pad_edge(held, rest, latch));
        CHECK(pad_edge(rest, strong, latch));
        CHECK(!pad_edge(strong, rest, latch));
    }
    uint8_t diagonal[28]={0};
    float axes[2]={-0.40f, 0.40f};
    memcpy(diagonal + 12, axes, sizeof axes);
    CHECK(pad_edge(rest, diagonal, latch));
    CHECK(!pad_edge(diagonal, rest, latch));
}
typedef struct {
    uint8_t prev[28];
    bool held[2];
} device;
static bool sample(device *dev, float left, float right, uint8_t buttons) {
    uint8_t current[28] = {0, buttons};
    memcpy(current+4, &left, 4);
    memcpy(current+12, &right, 4);
    bool pressed = pad_edge(dev->prev, current, dev->held);
    memcpy(dev->prev, current, 28);
    return pressed;
}
static void stick_noise(void) {
    device d = {0}, other = {0};
    CHECK(!sample(&d, .50f, -.50f, 0));
    CHECK(sample(&d, .51f, 0, 0));
    CHECK(!sample(&d, .49f, 0, 0));
    CHECK(!sample(&d, .51f, 0, 0));
    CHECK(sample(&other, .51f, 0, 0));  // Different controller
    CHECK(sample(&d, .49f, -.51f, 0));  // Right still armed
    CHECK(!sample(&d, .51f, -.49f, 0));
    CHECK(!sample(&d, .49f, -.51f, 0));
    CHECK(!sample(&d, .30f, -.30f, 0)); // Exactly 30% is not neutral
    CHECK(!sample(&d, .51f, -.51f, 0));
    CHECK(sample(&d, .51f, -.51f, 4));  // A button while both sticks are held
    CHECK(!sample(&d, .51f, -.51f, 0));
    CHECK(!sample(&d, .29f, -.49f, 0));
    CHECK(!sample(&d, .49f, -.51f, 0)); // Only left rearmed
    CHECK(sample(&d, .51f, -.51f, 0));
    CHECK(!sample(&d, .49f, -.29f, 0));
    CHECK(sample(&d, .49f, -.51f, 0));
    CHECK(!sample(&d, 0, 0, 0));
    CHECK(sample(&d, .51f, -.51f, 4));  // Simultaneous button and stick edges
    CHECK(!sample(&d, .51f, -.51f, 0));
}
static void mouse(void) {
    for(int i = 0; i < 15; ++i) CHECK(!mouse_motion(1,0,100+i));
    for(int i = 0; i < 20; ++i) CHECK(!mouse_motion(i%2 ? 2:-2,0,130+i*.004));
    CHECK(!mouse_motion(5,0,140));
    CHECK(!mouse_motion(6,0,141));
    CHECK(!mouse_motion(3,0,142));
    CHECK(!mouse_motion(3,0,142.012));
    CHECK(!mouse_motion(3,0,142.024));
    CHECK(mouse_motion(3,0,142.036));
    CHECK(!mouse_motion(0,0,142.037));
    CHECK(mouse_motion(-10,10,143));
    CHECK(!mouse_motion(6,0,144));
    CHECK(!mouse_motion(6,0,110));
    CHECK(mouse_motion(6,0,110.01));
}
int main(void) {
    input_sequence();
    gates();
    pad();
    stick_noise();
    mouse();
    printf("%u checks, %u failed\n", checks, failures);
    return failures != 0;
}
