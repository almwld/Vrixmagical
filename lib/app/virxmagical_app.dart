import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'app_theme.dart';
import '../features/home/home_screen.dart';
import '../services/vrix_settings_store.dart';

class VirxMagicalApp extends StatefulWidget {
  const VirxMagicalApp({super.key});

  @override
  State<VirxMagicalApp> createState() => _VirxMagicalAppState();
}

class _VirxMagicalAppState extends State<VirxMagicalApp> {
  @override
  void initState() {
    super.initState();
    unawaited(VrixSettingsStore.initialize());
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: VrixSettingsStore.preferences,
    builder: (context, _) {
      final settings = VrixSettingsStore.preferences.value;
      final rtl = settings['rtl'] as bool? ?? true;
      final animations = settings['animations'] as bool? ?? true;
      final textScale = (settings['textScale'] as num?)
          ?.toDouble().clamp(0.8, 1.4).toDouble() ?? 1.0;
      return MaterialApp(
        title: 'VirxMagical',
        debugShowCheckedModeBanner: false,
        theme: AppTheme.dark,
        locale: const Locale('ar'),
        supportedLocales: const [Locale('ar')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: const HomeScreen(),
        builder: (context, child) {
          final media = MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: !animations,
          );
          return MediaQuery(
            data: media,
            child: Directionality(
              textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
              child: child ?? const SizedBox.shrink(),
            ),
          );
        },
      );
    },
  );
}
