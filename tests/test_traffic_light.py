import unittest

import numpy as np

from constants import GREEN_LIGHT, RED_LIGHT, TARGET_RESOLUTION, YELLOW_LIGHT
from tracking_core.annotation_util import render_traffic_light
from tracking_core.structures import LightColor, TrackingFrame


class TrafficLightRenderingTest(unittest.TestCase):
    def test_active_lamp_is_visible_in_upper_right_at_multiple_resolutions(self):
        sizes = (TARGET_RESOLUTION[:2], (640, 480), (1920, 1080))
        phases = (
            (LightColor.RED, RED_LIGHT),
            (LightColor.YELLOW, YELLOW_LIGHT),
            (LightColor.GREEN, GREEN_LIGHT),
        )

        for width, height in sizes:
            for phase, color in phases:
                with self.subTest(width=width, height=height, phase=phase):
                    image = np.full((height, width, 3), 127, dtype=np.uint8)
                    frame = TrackingFrame(
                        frame_index=1,
                        time_offset=5000,
                        tracking_data=[],
                        raw_frame=image,
                        zone_clear_time=0,
                        in_count=0,
                        passed_through_count=0,
                        light_color=phase,
                        light_change_time=1000,
                        light_duration=15000,
                        frame_processing_time_ms=0,
                    )

                    render_traffic_light(frame, image)

                    lit = np.all(image == color, axis=2)
                    self.assertGreater(np.count_nonzero(lit), 100)
                    self.assertFalse(lit[:, : width * 3 // 4].any())
                    self.assertFalse(lit[height // 3 :, :].any())
