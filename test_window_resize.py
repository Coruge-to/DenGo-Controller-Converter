import ctypes
import os
import unittest
from ctypes import wintypes

os.environ["SDL_VIDEO_WINDOW_POS"] = "-4000,-4000"    # the test window is created outside the visible desktop

import pygame
from pygame._sdl2.video import Window

from window_resize import resize_window

WIDTH = 800
GATE_HEIGHT = 260
TALL_HEIGHT = 620
SWITCHES = 200


def gui_objects():
    """(GDI, USER) object counts of this process."""
    kernel32 = ctypes.WinDLL("kernel32")
    kernel32.GetCurrentProcess.restype = ctypes.c_void_p
    user32 = ctypes.WinDLL("user32")
    user32.GetGuiResources.argtypes = [ctypes.c_void_p, wintypes.DWORD]
    process = kernel32.GetCurrentProcess()
    return user32.GetGuiResources(process, 0), user32.GetGuiResources(process, 1)


def os_client_size():
    user32 = ctypes.WinDLL("user32")
    user32.GetClientRect.argtypes = [ctypes.c_void_p, ctypes.POINTER(wintypes.RECT)]
    rect = wintypes.RECT()
    user32.GetClientRect(pygame.display.get_wm_info()["window"], ctypes.byref(rect))
    return rect.right, rect.bottom


class WindowResizeTests(unittest.TestCase):
    def setUp(self):
        pygame.display.init()
        self.addCleanup(pygame.display.quit)
        pygame.display.set_mode((WIDTH, TALL_HEIGHT))
        pygame.event.pump()

    def test_window_and_drawing_surface_follow_the_requested_height(self):
        for index in range(20):
            height = GATE_HEIGHT if index % 2 == 0 else TALL_HEIGHT
            surface = resize_window(WIDTH, height)
            self.assertEqual(surface.get_size(), (WIDTH, height))
            self.assertEqual(os_client_size(), (WIDTH, height))
            self.assertIs(surface, pygame.display.get_surface())

    def test_a_height_change_is_followed_by_an_expose_event_and_drawing_is_not(self):
        # main.py redraws on WINDOWEXPOSED: it has to arrive after a height change, and a redraw must not cause the next one
        pygame.event.clear()
        surface = resize_window(WIDTH, GATE_HEIGHT)
        self.assertIn(pygame.WINDOWEXPOSED, [event.type for event in pygame.event.get()])
        surface.fill((30, 30, 30))
        pygame.display.flip()
        self.assertNotIn(pygame.WINDOWEXPOSED, [event.type for event in pygame.event.get()])

    def test_restoring_a_window_resized_while_minimized_asks_for_a_redraw(self):
        # What is drawn while the window is minimized is silently discarded, so after restoring it the previous screen is still there
        # (cut off or partly filled if the height changed in between). WINDOWEXPOSED is the only signal to draw again.
        user32 = ctypes.WinDLL("user32")
        user32.ShowWindow.argtypes = [ctypes.c_void_p, ctypes.c_int]
        window = pygame.display.get_wm_info()["window"]
        user32.ShowWindow(window, 7)    # SW_SHOWMINNOACTIVE
        pygame.event.pump()
        surface = resize_window(WIDTH, GATE_HEIGHT)
        surface.fill((30, 30, 30))
        pygame.display.flip()
        pygame.event.clear()
        user32.ShowWindow(window, 4)    # SW_SHOWNOACTIVATE
        self.assertIn(pygame.WINDOWEXPOSED, [event.type for event in pygame.event.get()])

    def test_mouse_input_after_a_height_change_refers_to_a_live_window_object(self):
        # A window wrapper that was freed after resizing crashed the application as soon as the mouse moved over it
        user32 = ctypes.WinDLL("user32")
        user32.PostMessageW.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_size_t, ctypes.c_ssize_t]
        hwnd = pygame.display.get_wm_info()["window"]
        seen = 0
        for index in range(40):
            resize_window(WIDTH, GATE_HEIGHT if index % 2 == 0 else TALL_HEIGHT)
            filler = [object() for _ in range(3000)] + [[index] * 8 for _ in range(3000)]    # reuses freed memory
            user32.PostMessageW(hwnd, 0x0200, 0, (50 << 16) | (20 + index))    # WM_MOUSEMOVE
            for event in pygame.event.get():
                if event.type == pygame.MOUSEMOTION:
                    self.assertIsInstance(event.window, Window)
                    seen += 1
        self.assertGreater(seen, 0)

    def test_the_new_area_can_be_drawn_after_growing(self):
        resize_window(WIDTH, GATE_HEIGHT)
        surface = resize_window(WIDTH, TALL_HEIGHT)
        surface.fill((10, 20, 30))
        pygame.display.flip()
        self.assertEqual(tuple(surface.get_at((WIDTH - 1, TALL_HEIGHT - 1)))[:3], (10, 20, 30))

    def test_repeated_height_switches_do_not_accumulate_gdi_or_user_objects(self):
        def switch(count):
            for index in range(count):
                surface = resize_window(WIDTH, GATE_HEIGHT if index % 2 == 0 else TALL_HEIGHT)
                surface.fill((30, 30, 30))
                pygame.display.flip()
                pygame.event.pump()

        switch(4)    # one-time allocations of the first switches are not a leak
        gdi_before, user_before = gui_objects()
        switch(SWITCHES)
        gdi_after, user_after = gui_objects()
        # set_mode() would add 3 * SWITCHES GDI and SWITCHES USER objects here
        self.assertLess(gdi_after - gdi_before, 20)
        self.assertLess(user_after - user_before, 20)


if __name__ == "__main__":
    unittest.main(verbosity=2)
