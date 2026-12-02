import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'ai/local_llm/local_llm_runtime_manager.dart';
import 'state/pureread_controller.dart';
import 'theme/pureread_theme.dart';
import 'ui/liquid_glass.dart';
import 'ui/pureread_shell.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Enable high-refresh-rate (120Hz–185Hz) touch resampling without idle frames.
  GestureBinding.instance.resamplingEnabled = true;

  // Edge-to-edge transparent system bars so Liquid Glass light field spans full display.
  unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
  await LiquidGlassShaderEngine.warmUp();

  const systemChannel = MethodChannel('app.pureread/system');
  systemChannel.setMethodCallHandler((call) async {
    if (call.method == 'onTrimMemory') {
      unawaited(LocalLlmRuntimeManager.instance.handleMemoryPressure());
    }
    return null;
  });

  final controller = await PureReadController.bootstrap();
  runApp(PureReadApp(controller: controller));
}

class PureReadApp extends StatefulWidget {
  const PureReadApp({super.key, required this.controller});

  final PureReadController controller;

  @override
  State<PureReadApp> createState() => _PureReadAppState();
}

class _PureReadAppState extends State<PureReadApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_onChanged);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didHaveMemoryPressure() {
    unawaited(widget.controller.runtimeManager.handleMemoryPressure());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        widget.controller.cloudSync.setAppForeground(true);
        break;
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        widget.controller.cloudSync.setAppForeground(false);
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'PureRead',
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      themeMode: widget.controller.settings.themeMode,
      theme: buildPureReadTheme(Brightness.light),
      darkTheme: buildPureReadTheme(Brightness.dark),
      scrollBehavior: const _PureReadScrollBehavior(),
      builder: (context, child) {
        final isDark = Theme.of(context).brightness == Brightness.dark;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
            statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarDividerColor: Colors.transparent,
            systemNavigationBarIconBrightness:
                isDark ? Brightness.light : Brightness.dark,
          ),
          child: child ?? const SizedBox.shrink(),
        );
      },
      home: PureReadShell(controller: widget.controller),
    );
  }
}

/// 允许触屏、鼠标与触控板拖拽，保障双端流畅下拉刷新同步
class _PureReadScrollBehavior extends MaterialScrollBehavior {
  const _PureReadScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
    PointerDeviceKind.touch,
    PointerDeviceKind.mouse,
    PointerDeviceKind.trackpad,
    PointerDeviceKind.stylus,
    PointerDeviceKind.unknown,
  };
}
