import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:vpn_client/ui/orbit_cloud_outline.g.dart';
import 'package:vpn_client/ui/orbit_contour.dart';

void main() {
  test('track follows the real outline and clears the artwork clip', () {
    final cloud = buildOrbitCloudOutline();
    final metric = cloud.computeMetrics().single;
    final outlineSamples = [
      for (var i = 0; i < 720; i++)
        metric.getTangentForOffset(i * metric.length / 720)!.position,
    ];
    const sampleCount = 160;
    const aura = 103.0;
    const clip = Rect.fromLTWH(
      (1 - 1 / 1.12) * 640,
      (1 - .75 / 1.12) * 640,
      1280 / 1.12,
      1280 * .75 / 1.12,
    );
    final points = [
      for (var i = 0; i < sampleCount; i++)
        orbitContourPosition(i / sampleCount),
    ];

    expect(points.first, orbitSphereRest);
    expect(orbitContourPosition(1), orbitSphereRest);
    expect(
      (orbitContourPosition(-.05) - orbitContourPosition(.95)).distance,
      lessThan(.01),
    );
    for (final p in points) {
      expect(cloud.contains(p), isFalse, reason: 'center outside at $p');
      expect(
        clip.deflate(aura).contains(p),
        isTrue,
        reason: 'uncropped aura at $p',
      );
      final gap = outlineSamples
          .map((sample) => (sample - p).distance)
          .reduce(math.min);
      expect(gap, inInclusiveRange(8, 41), reason: 'contour distance at $p');
    }

    // The shallow indentation at the bottom of the real cloud is preserved.
    Offset bottom(double x) => points
        .where((point) => point.dy > 850)
        .reduce((a, b) => (a.dx - x).abs() < (b.dx - x).abs() ? a : b);
    expect(bottom(625).dy, lessThan(bottom(790).dy - 12));

    final distances = [
      for (var i = 0; i < sampleCount; i++)
        (points[(i + 1) % sampleCount] - points[i]).distance,
    ];
    final average = distances.reduce((a, b) => a + b) / sampleCount;
    for (final step in distances) {
      expect(step, closeTo(average, average * .15));
    }
  });
}
