import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/stellar_theme.dart';
import '../../../l10n/stellar_translations.dart';

class WelcomeScreen extends StatefulWidget {
  const WelcomeScreen({super.key});

  @override
  State<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends State<WelcomeScreen> {
  final _controller = PageController();
  int _page = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cards = <_ValueProp>[
      _ValueProp(icon: Icons.shield_outlined, title: stellarText(context, "Private"), body: stellarText(context, "No phone number required. No permanent servers holding your messages.")),
      _ValueProp(icon: Icons.timer_outlined, title: stellarText(context, "Ephemeral"), body: stellarText(context, "Messages disappear automatically — nothing lingers after your chat.")),
      _ValueProp(icon: Icons.flash_on_outlined, title: stellarText(context, "Fast"), body: stellarText(context, "A lightweight relay and modern encryption keep things quick and responsive.")),
    ];
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          Image.asset(
            'assets/images/stellar_background.jpg',
            fit: BoxFit.cover,
          ),
          Container(
            color: Colors.black.withOpacity(0.58),
          ),
          SafeArea(
            child: Column(
          children: [
            Expanded(
              child: PageView.builder(
                controller: _controller,
                onPageChanged: (i) => setState(() => _page = i),
                itemCount: cards.length,
                itemBuilder: (context, i) => cards[i],
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(
                cards.length,
                (i) => AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  margin: const EdgeInsets.symmetric(horizontal: 4),
                  width: i == _page ? 20 : 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: i == _page ? StellarColors.accentBlue : StellarColors.bgElevated,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(24),
              child: SizedBox(
                width: double.infinity,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        onPressed: () => context.go('/onboarding/identity'),
                        child: Text(stellarText(context, "Get Started")),
                      ),
                    ),
                    TextButton(
                      onPressed: () => context.go('/onboarding/restore'),
                      child: Text(stellarText(context, 'Restore account')),
                    ),
                  ],
                ),
              ),
            ),
          ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ValueProp extends StatelessWidget {
  const _ValueProp({required this.icon, required this.title, required this.body});
  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final compact = constraints.maxHeight < 260;
      final diameter = compact ? 52.0 : 88.0;
      return SingleChildScrollView(
        primary: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 32, vertical: compact ? 8 : 32),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  width: diameter,
                  height: diameter,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: StellarColors.stellarGradient,
                  ),
                  child: Icon(icon, color: Colors.white, size: compact ? 26 : 36),
                ),
                SizedBox(height: compact ? 12 : 24),
                Text(title,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700)),
                const SizedBox(height: 12),
                Text(body,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: StellarColors.textSecondary)),
              ],
            ),
          ),
        ),
      );
    });
  }
}
