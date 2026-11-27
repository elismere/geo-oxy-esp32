import 'dart:convert';
import 'dart:math' as math;
import 'package:latlong2/latlong.dart';

enum ProjectionModel {
  wgs84Enu,
  spherical,
}

enum PayloadFormat {
  csv,
  json,
}

class OxyResult {
  final LatLng origin;
  final LatLng target;
  final double x; // East (+X) in meters
  final double y; // North (+Y) in meters
  final double planarDistance; // sqrt(x^2 + y^2) in meters
  final double geodesicDistance; // Haversine distance in meters
  final double compassBearingDeg; // 0..360 clockwise from North (+Y)
  final double cartesianAngleDeg; // -180..180 CCW from East (+X)
  final ProjectionModel model;

  const OxyResult({
    required this.origin,
    required this.target,
    required this.x,
    required this.y,
    required this.planarDistance,
    required this.geodesicDistance,
    required this.compassBearingDeg,
    required this.cartesianAngleDeg,
    required this.model,
  });

  String toCsvPayload() {
    return 'OXY,'
        '${x.toStringAsFixed(3)},'
        '${y.toStringAsFixed(3)},'
        '${planarDistance.toStringAsFixed(3)},'
        '${compassBearingDeg.toStringAsFixed(2)},'
        '${origin.latitude.toStringAsFixed(6)},'
        '${origin.longitude.toStringAsFixed(6)},'
        '${target.latitude.toStringAsFixed(6)},'
        '${target.longitude.toStringAsFixed(6)}\n';
  }

  String toJsonPayload() {
    return jsonEncode({
      'x': double.parse(x.toStringAsFixed(3)),
      'y': double.parse(y.toStringAsFixed(3)),
      'd': double.parse(planarDistance.toStringAsFixed(3)),
      'brg': double.parse(compassBearingDeg.toStringAsFixed(2)),
      'lat1': double.parse(origin.latitude.toStringAsFixed(6)),
      'lng1': double.parse(origin.longitude.toStringAsFixed(6)),
      'lat2': double.parse(target.latitude.toStringAsFixed(6)),
      'lng2': double.parse(target.longitude.toStringAsFixed(6)),
    });
  }

  String formatPayload(PayloadFormat format) {
    return format == PayloadFormat.csv ? toCsvPayload() : toJsonPayload();
  }
}

class OxyCalculator {
  static const double wgs84A = 6378137.0;
  static const double wgs84F = 1.0 / 298.257223563;
  static const double wgs84E2 = 2.0 * wgs84F - wgs84F * wgs84F;
  static const double earthMeanRadius = 6371000.0;

  static double _degToRad(double deg) => deg * math.pi / 180.0;
  static double _radToDeg(double rad) => rad * 180.0 / math.pi;

  static (double rM, double rN) _radiiAtLat(double latRad, ProjectionModel model) {
    if (model == ProjectionModel.spherical) {
      return (earthMeanRadius, earthMeanRadius);
    }
    final sinPhi = math.sin(latRad);
    final denom = math.sqrt(1.0 - wgs84E2 * sinPhi * sinPhi);
    final rM = wgs84A * (1.0 - wgs84E2) / (denom * denom * denom);
    final rN = wgs84A / denom;
    return (rM, rN);
  }

  /// Haversine geodesic distance in meters.
  static double haversineDistance(LatLng p1, LatLng p2) {
    final phi1 = _degToRad(p1.latitude);
    final phi2 = _degToRad(p2.latitude);
    final dPhi = _degToRad(p2.latitude - p1.latitude);
    final dLambda = _degToRad(p2.longitude - p1.longitude);

    final a = math.sin(dPhi / 2) * math.sin(dPhi / 2) +
        math.cos(phi1) * math.cos(phi2) * math.sin(dLambda / 2) * math.sin(dLambda / 2);
    final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
    return earthMeanRadius * c;
  }

  /// Converts Geotag Point 1 (Origin O) and Point 2 (Target P) into local Oxy (meters).
  static OxyResult geotagToOxy(
    LatLng origin,
    LatLng target, {
    ProjectionModel model = ProjectionModel.wgs84Enu,
  }) {
    final phiM = _degToRad((origin.latitude + target.latitude) * 0.5);
    final (rM, rN) = _radiiAtLat(phiM, model);

    final dPhi = _degToRad(target.latitude - origin.latitude);
    final dLambda = _degToRad(target.longitude - origin.longitude);

    final x = dLambda * rN * math.cos(phiM);
    final y = dPhi * rM;
    final planarDistance = math.sqrt(x * x + y * y);
    final geodesicDistance = haversineDistance(origin, target);

    var bearing = _radToDeg(math.atan2(x, y));
    if (bearing < 0) bearing += 360.0;
    if (bearing >= 360.0) bearing -= 360.0;

    final cartesianAngle = _radToDeg(math.atan2(y, x));

    return OxyResult(
      origin: origin,
      target: target,
      x: x,
      y: y,
      planarDistance: planarDistance,
      geodesicDistance: geodesicDistance,
      compassBearingDeg: bearing,
      cartesianAngleDeg: cartesianAngle,
      model: model,
    );
  }

  /// Inverse: computes Target Geotag from Origin O and local Oxy (x, y) in meters.
  static LatLng oxyToGeotag(
    LatLng origin,
    double xMeters,
    double yMeters, {
    ProjectionModel model = ProjectionModel.wgs84Enu,
  }) {
    final phi1 = _degToRad(origin.latitude);
    // Two-step iteration using mean latitude for sub-millimeter invertibility.
    var phiM = phi1;
    double lat2 = origin.latitude;
    double lng2 = origin.longitude;

    for (var i = 0; i < 2; i++) {
      final (rM, rN) = _radiiAtLat(phiM, model);
      lat2 = origin.latitude + _radToDeg(yMeters / rM);
      final cosPhiM = math.cos(phiM).abs() < 1e-9 ? 1e-9 : math.cos(phiM);
      lng2 = origin.longitude + _radToDeg(xMeters / (rN * cosPhiM));
      phiM = _degToRad((origin.latitude + lat2) * 0.5);
    }

    return LatLng(lat2, lng2);
  }
}
