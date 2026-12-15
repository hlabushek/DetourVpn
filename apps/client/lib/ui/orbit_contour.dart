import 'dart:math' as math;
import 'dart:ui';

import 'orbit_cloud_outline.g.dart';

/// The sphere's center in the approved SVG (before it starts moving).
const orbitSphereRest = Offset(838, 438);

final _cloudLane = _buildLane().computeMetrics().single;

/// Returns the sphere center in the SVG's coordinate system at a fraction
/// of the path's length. Negative turns also work for the settling motion.
Offset orbitContourPosition(double turns) {
  final fraction = turns % 1;
  if (fraction == 0) return orbitSphereRest;
  return _cloudLane.getTangentForOffset(fraction * _cloudLane.length)!.position;
}

Path _buildLane() {
  const count = 320;
  const gap = 35.0;
  final outline = buildOrbitCloudOutline().computeMetrics().single;
  Offset sample(double distance) =>
      outline.getTangentForOffset(distance % outline.length)!.position;

  final offsetPoints = <Offset>[];
  var closest = 0;
  var closestDistance = double.infinity;
  for (var i = 0; i < count; i++) {
    final s = i * outline.length / count;
    final p = sample(s);
    // Average each side of the Bézier joins so the offset cannot wobble.
    final tangent = sample(s + 7) - sample(s - 7);
    // The SVG outline is clockwise in screen coordinates.
    final outward = Offset(tangent.dy, -tangent.dx) / tangent.distance;
    final offset = p + outward * gap;
    offsetPoints.add(offset);
    final d = (offset - orbitSphereRest).distanceSquared;
    if (d < closestDistance) {
      closest = i;
      closestDistance = d;
    }
  }

  // Blend only near the start back to the exact approved resting position.
  // Leave the rest of the track at a constant distance from the silhouette.
  final correction = orbitSphereRest - offsetPoints[closest];
  final points = [
    for (var i = 0; i < count; i++)
      offsetPoints[(closest + i) % count] +
          correction * (1 - _smooth(math.min(i, count - i) / (count * .095))),
  ];
  points[0] = orbitSphereRest;

  final path = Path()..moveTo(points.first.dx, points.first.dy);
  for (var i = 0; i < count; i++) {
    final a = points[i];
    final b = points[(i + 1) % count];
    final c1 = a + (b - points[(i - 1) % count]) / 6;
    final c2 = b - (points[(i + 2) % count] - a) / 6;
    path.cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, b.dx, b.dy);
  }
  return path..close();
}

double _smooth(double x) {
  final t = x.clamp(0.0, 1.0);
  return t * t * (3 - 2 * t);
}
