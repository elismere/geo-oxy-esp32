import json
import math
import unittest

WGS84_A = 6378137.0
WGS84_F = 1.0 / 298.257223563
WGS84_E2 = 2.0 * WGS84_F - WGS84_F * WGS84_F
EARTH_MEAN_RADIUS = 6371000.0


def radii_at_lat(lat_rad: float, model: str = "wgs84") -> tuple[float, float]:
    if model == "spherical":
        return EARTH_MEAN_RADIUS, EARTH_MEAN_RADIUS
    sin_phi = math.sin(lat_rad)
    denom = math.sqrt(1.0 - WGS84_E2 * sin_phi * sin_phi)
    r_m = WGS84_A * (1.0 - WGS84_E2) / (denom ** 3)
    r_n = WGS84_A / denom
    return r_m, r_n


def haversine_distance(lat1: float, lng1: float, lat2: float, lng2: float) -> float:
    phi1 = math.radians(lat1)
    phi2 = math.radians(lat2)
    d_phi = math.radians(lat2 - lat1)
    d_lambda = math.radians(lng2 - lng1)
    a = (
        math.sin(d_phi / 2.0) ** 2
        + math.cos(phi1) * math.cos(phi2) * math.sin(d_lambda / 2.0) ** 2
    )
    return 2.0 * EARTH_MEAN_RADIUS * math.atan2(math.sqrt(a), math.sqrt(1.0 - a))


def geotag_to_oxy(
    lat1: float, lng1: float, lat2: float, lng2: float, model: str = "wgs84"
) -> dict:
    phi_m = math.radians((lat1 + lat2) * 0.5)
    r_m, r_n = radii_at_lat(phi_m, model)
    d_phi = math.radians(lat2 - lat1)
    d_lambda = math.radians(lng2 - lng1)

    x = d_lambda * r_n * math.cos(phi_m)
    y = d_phi * r_m
    planar_distance = math.hypot(x, y)
    geodesic_distance = haversine_distance(lat1, lng1, lat2, lng2)

    bearing = math.degrees(math.atan2(x, y))
    if bearing < 0.0:
        bearing += 360.0
    if bearing >= 360.0:
        bearing -= 360.0

    cartesian_angle = math.degrees(math.atan2(y, x))
    return {
        "x": x,
        "y": y,
        "planar_distance": planar_distance,
        "geodesic_distance": geodesic_distance,
        "bearing": bearing,
        "cartesian_angle": cartesian_angle,
    }


def oxy_to_geotag(
    lat1: float, lng1: float, x_meters: float, y_meters: float, model: str = "wgs84"
) -> tuple[float, float]:
    phi_m = math.radians(lat1)
    lat2, lng2 = lat1, lng1
    for _ in range(2):
        r_m, r_n = radii_at_lat(phi_m, model)
        lat2 = lat1 + math.degrees(y_meters / r_m)
        cos_phi_m = math.cos(phi_m)
        if abs(cos_phi_m) < 1e-9:
            cos_phi_m = 1e-9
        lng2 = lng1 + math.degrees(x_meters / (r_n * cos_phi_m))
        phi_m = math.radians((lat1 + lat2) * 0.5)
    return lat2, lng2


def format_csv_payload(lat1: float, lng1: float, lat2: float, lng2: float, res: dict) -> str:
    return (
        f"OXY,{res['x']:.3f},{res['y']:.3f},{res['planar_distance']:.3f},"
        f"{res['bearing']:.2f},{lat1:.6f},{lng1:.6f},{lat2:.6f},{lng2:.6f}\n"
    )


def format_json_payload(lat1: float, lng1: float, lat2: float, lng2: float, res: dict) -> str:
    return json.dumps(
        {
            "x": round(res["x"], 3),
            "y": round(res["y"], 3),
            "d": round(res["planar_distance"], 3),
            "brg": round(res["bearing"], 2),
            "lat1": round(lat1, 6),
            "lng1": round(lng1, 6),
            "lat2": round(lat2, 6),
            "lng2": round(lng2, 6),
        },
        separators=(",", ":"),
    )


class TestOxyMath(unittest.TestCase):
    def test_equator_benchmarks(self):
        # 0.001 deg East along equator ~ 111.319 m on WGS84
        east = geotag_to_oxy(0.0, 0.0, 0.0, 0.001, model="wgs84")
        self.assertAlmostEqual(east["x"], 111.319491, places=3)
        self.assertAlmostEqual(east["y"], 0.0, places=6)
        self.assertAlmostEqual(east["bearing"], 90.0, places=4)
        self.assertAlmostEqual(east["cartesian_angle"], 0.0, places=4)

        # 0.001 deg North from equator ~ 110.574 m on WGS84 (flattening reduces meridional radius)
        north = geotag_to_oxy(0.0, 0.0, 0.001, 0.0, model="wgs84")
        self.assertAlmostEqual(north["x"], 0.0, places=6)
        self.assertAlmostEqual(north["y"], 110.574389, places=3)
        self.assertAlmostEqual(north["bearing"], 0.0, places=4)
        self.assertAlmostEqual(north["cartesian_angle"], 90.0, places=4)

    def test_hcmc_benchmark(self):
        lat1, lng1 = 10.762622, 106.660172
        # 0.001 deg North and 0.001 deg East at ~10.76 deg N
        res_north = geotag_to_oxy(lat1, lng1, lat1 + 0.001, lng1, model="wgs84")
        self.assertTrue(110.5 < res_north["y"] < 110.7)
        self.assertAlmostEqual(res_north["x"], 0.0, places=6)

        res_east = geotag_to_oxy(lat1, lng1, lat1, lng1 + 0.001, model="wgs84")
        self.assertTrue(109.2 < res_east["x"] < 109.5)
        self.assertAlmostEqual(res_east["y"], 0.0, places=6)

    def test_round_trip_sub_millimeter(self):
        origins = [
            (10.762622, 106.660172),
            (37.422065, -122.084090),
            (-33.856784, 151.215297),
            (51.500729, -0.124625),
        ]
        offsets = [
            (0.0, 0.0),
            (45.25, 118.75),
            (-320.5, 89.12),
            (1250.0, -940.25),
            (-15.4, -22.8),
        ]

        for model in ("wgs84", "spherical"):
            for lat1, lng1 in origins:
                for x_target, y_target in offsets:
                    lat2, lng2 = oxy_to_geotag(lat1, lng1, x_target, y_target, model=model)
                    recovered = geotag_to_oxy(lat1, lng1, lat2, lng2, model=model)
                    self.assertLess(abs(recovered["x"] - x_target), 1e-3)
                    self.assertLess(abs(recovered["y"] - y_target), 1e-3)

    def test_payload_formats(self):
        lat1, lng1 = 10.762622, 106.660172
        lat2, lng2 = 10.763450, 106.661210
        res = geotag_to_oxy(lat1, lng1, lat2, lng2, model="wgs84")

        csv_str = format_csv_payload(lat1, lng1, lat2, lng2, res)
        self.assertTrue(csv_str.startswith("OXY,"))
        self.assertTrue(csv_str.endswith("\n"))
        parts = csv_str.strip().split(",")
        self.assertEqual(len(parts), 9)
        self.assertAlmostEqual(float(parts[1]), res["x"], places=2)
        self.assertAlmostEqual(float(parts[2]), res["y"], places=2)

        json_str = format_json_payload(lat1, lng1, lat2, lng2, res)
        parsed = json.loads(json_str)
        self.assertAlmostEqual(parsed["x"], res["x"], places=2)
        self.assertAlmostEqual(parsed["y"], res["y"], places=2)
        self.assertAlmostEqual(parsed["d"], res["planar_distance"], places=2)
        self.assertAlmostEqual(parsed["brg"], res["bearing"], places=1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
