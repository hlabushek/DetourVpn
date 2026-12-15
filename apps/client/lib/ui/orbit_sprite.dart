import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'motion.dart';
import 'orbit_contour.dart';

/// UI intent supplied by the home screen. Never a source of tunnel state.
enum OrbitMotionCue { quiet, waiting, confirmed }

/// Moves one SVG sphere over a stationary cloud. Only the decorative layer
/// listens to frame ticks; text, buttons and tunnel logic do not.
class OrbitSprite extends StatefulWidget {
  const OrbitSprite({
    super.key,
    required this.cue,
    required this.artworkSide,
    required this.sphere,
    this.rim,
  });

  final OrbitMotionCue cue;
  final double artworkSide;
  final Widget sphere;
  final Widget? rim;

  @override
  State<OrbitSprite> createState() => _OrbitSpriteState();
}

class _OrbitSpriteState extends State<OrbitSprite>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const _startDelay = Duration(milliseconds: 150);
  static const _tourDuration = Duration(milliseconds: 2400);
  static const _resolveDuration = Duration(milliseconds: 360);

  late final AnimationController _tour = AnimationController(
    vsync: this,
    duration: _tourDuration,
  );
  late final AnimationController _resolve = AnimationController(
    vsync: this,
    duration: _resolveDuration,
  );
  late final Listenable _animation = Listenable.merge([_tour, _resolve]);

  Timer? _delay;
  bool _contextAllowsMotion = false;
  bool _foreground = true;
  double _settleFrom = 0;

  bool get _enabled => _contextAllowsMotion && _foreground;

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    final state = binding.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    binding.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _contextAllowsMotion =
        !OrbitMotion.reduced(context) &&
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) != false;
    _sync();
  }

  @override
  void didUpdateWidget(OrbitSprite oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cue != widget.cue) {
      _sync(previous: oldWidget.cue);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _sync();
  }

  void _sync({OrbitMotionCue? previous}) {
    if (!_enabled || widget.cue == OrbitMotionCue.quiet) {
      _reset();
      return;
    }
    if (widget.cue == OrbitMotionCue.waiting) {
      if (_resolve.isAnimating) _resolve.reset();
      if (!_tour.isAnimating && _delay == null) {
        _delay = Timer(_startDelay, () {
          _delay = null;
          if (mounted && _enabled && widget.cue == OrbitMotionCue.waiting) {
            _tour.repeat();
          }
        });
      }
      return;
    }
    if (previous == OrbitMotionCue.waiting) {
      // Text/controls have already resolved. Stop the waiting loop and take
      // the shorter part of the orbit back to the original resting position.
      final fraction = _tour.value;
      _reset();
      _settleFrom = fraction <= .5 ? fraction : fraction - 1;
      _resolve.forward();
    }
  }

  void _reset() {
    _delay?.cancel();
    _delay = null;
    if (_tour.isAnimating || _tour.value != 0) _tour.reset();
    if (_resolve.isAnimating || _resolve.value != 0) _resolve.reset();
    _settleFrom = 0;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _delay?.cancel();
    _tour.dispose();
    _resolve.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _animation,
    child: widget.sphere,
    builder: (context, sphere) {
      final resolving = _resolve.isAnimating;
      final blend = Curves.easeOutCubic.transform(_resolve.value);
      final turns = resolving ? _settleFrom * (1 - blend) : _tour.value;
      final position =
          (orbitContourPosition(turns) - const Offset(640, 640)) *
          (widget.artworkSide / 1280);
      return Stack(
        fit: StackFit.expand,
        children: [
          if (resolving && widget.rim != null)
            Opacity(
              key: const Key('orbit-success-rim'),
              opacity: .8 * math.sin(math.pi * _resolve.value),
              child: widget.rim,
            ),
          Center(
            child: Transform.translate(
              key: const Key('orbit-moving-sphere'),
              offset: position,
              child: SizedBox.square(
                dimension: widget.artworkSide * (206 / 1280),
                child: sphere,
              ),
            ),
          ),
        ],
      );
    },
  );
}
