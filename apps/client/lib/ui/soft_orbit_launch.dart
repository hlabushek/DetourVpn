import 'package:flutter/material.dart';

import '../orbit_widgets.dart' show OrbitBackdrop;
import 'motion.dart';
import 'soft_orbit_entrance.dart';

/// One short launch overlay; [child] stays mounted while it is covered.
class SoftOrbitLaunch extends StatefulWidget {
  const SoftOrbitLaunch({super.key, required this.child});

  final Widget child;

  @override
  State<SoftOrbitLaunch> createState() => _SoftOrbitLaunchState();
}

class _SoftOrbitLaunchState extends State<SoftOrbitLaunch>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const _rest = Duration(milliseconds: 80);
  static const _fadeDuration = Duration(milliseconds: 160);
  static final _fadeStart = SoftOrbitEntrance.motionDuration + _rest;
  static final _duration = _fadeStart + _fadeDuration;
  static final _fade = Interval(
    _fadeStart.inMicroseconds / _duration.inMicroseconds,
    1,
    curve: Curves.easeInOut,
  );

  late final _launch = AnimationController(vsync: this, duration: _duration);
  late bool _foreground;
  bool _began = false;
  bool _visibleMotion = false;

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
    _visibleMotion =
        !OrbitMotion.reduced(context) &&
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) != false;
    _syncMotion();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _syncMotion();
  }

  void _syncMotion() {
    if (!_foreground || !_visibleMotion) {
      _began = true;
      if (!_launch.isCompleted) _launch.value = 1;
    } else if (!_began) {
      _began = true;
      _launch.forward();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _launch.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _launch,
      child: widget.child,
      builder: (context, child) {
        final covering = _launch.value < 1;
        return Stack(
          fit: StackFit.expand,
          children: [
            ExcludeFocus(
              excluding: covering,
              child: ExcludeSemantics(
                excluding: covering,
                child: AbsorbPointer(absorbing: covering, child: child),
              ),
            ),
            if (covering)
              Opacity(
                key: const Key('soft-orbit-launch-overlay'),
                opacity: 1 - _fade.transform(_launch.value),
                child: Focus(
                  autofocus: true,
                  skipTraversal: true,
                  includeSemantics: false,
                  onKeyEvent: (_, _) => KeyEventResult.handled,
                  child: const _LaunchArtwork(),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _LaunchArtwork extends StatelessWidget {
  const _LaunchArtwork();

  @override
  Widget build(BuildContext context) {
    return OrbitBackdrop(
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 240,
                    child: SoftOrbitEntrance(height: 180),
                  ),
                  Text(
                    'DetourVPN',
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                      letterSpacing: .5,
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
