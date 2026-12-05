/* SDL as the engine sees it; build.zig translates this for `sdl.zig`. */
#define SDL_MAIN_HANDLED 1
#define SDL_DISABLE_ARM_NEON_H 1
#include <SDL.h>
#include <SDL_syswm.h>
