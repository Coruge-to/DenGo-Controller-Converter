"""Changes the size of the already created pygame window without calling pygame.display.set_mode().

With pygame 2.6.1 (SDL 2.28.4) on Windows every set_mode() call that changes the height leaves 3 GDI objects and 1 USER object behind. DenGo
switches the height whenever the number of running target applications changes, so a long running instance walks towards the per-process
limit of 10000 GDI objects (6325 was observed after about five days). Resizing the window itself does not leak.
"""
import pygame
from pygame._sdl2.video import Window


_window = None


def resize_window(width, height):
    """Resizes the display window and returns the display surface to draw on (the previous surface must not be used any more)."""
    global _window
    # from_display_module() stores a pointer to the returned object in the SDL window without keeping it alive, and every later mouse or
    # window event follows that pointer. The object must stay referenced, otherwise the next event crashes the process.
    _window = Window.from_display_module()
    _window.size = (width, height)
    return pygame.display.get_surface()
