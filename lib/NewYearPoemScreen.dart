// AI-powered New Year poem generator.
//
// Mirrors the Thanksgiving app's screen, with:
//   - Midnight-blue + gold palette instead of autumn orange
//   - `occasion: "New Year"` sent to the shared Cloudflare Worker (same URL,
//     same token, same `x-app-token` header)
//   - Self-contained RewardedAd loader (this project has no AdManager singleton)
//
// Flow:
//   1. User types a name, picks a tone, taps Generate.
//   2. Daily limit check (max 4 poems per calendar day via SharedPreferences).
//   3. No internet → hard block.
//      Ad ready → show rewarded ad → on reward, generate.
//      Ad not ready, online → one courtesy generation per load-fail window.
//      Courtesy used, ad still not ready → disabled until next ad lands.
//   4. On success, counter is incremented and the poem is shown in a card
//      that can be shared as a PNG.
//
// CONFIG constants are at the top of the file. `useMock` = true for
// screenshot / demo mode (bypasses ad and network entirely).



import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'data/Strings.dart';

// ============================================================================
// CONFIG
// ============================================================================

/// `true` returns a fake local poem and skips the rewarded ad. Flip to false
/// once backend is live. In production builds, prefer passing APP_TOKEN via
/// `--dart-define=APP_TOKEN=...` so the token never lives in source control.
const bool useMock = false;

/// Dedicated Cloudflare Worker for the New Year app.
/// Separate from Thanksgiving so you can track usage + spend per app in the
/// Cloudflare and Anthropic dashboards.
const String workerUrl =
    'https://new-year-ai.kuber-apps.workers.dev';

/// Same 32-char value as `wrangler secret put APP_TOKEN`. Prefer the
/// `--dart-define=APP_TOKEN=xxx` build-time injection so the token stays out
/// of source files.
const String appToken = String.fromEnvironment(
  'APP_TOKEN',
  defaultValue: 'REPLACE_WITH_32_CHAR_TOKEN',
);

/// Sent to the Worker so it writes the poem for THIS holiday.
const String occasion = 'New Year';

/// Max AI generations per calendar day.
const int dailyLimit = 4;

/// Tones the user can pick — must match the Worker's TONES whitelist.
const List<String> _tones = <String>[
  'Heartfelt',
  'Funny',
  'Romantic',
  'Formal',
];

// ============================================================================
// NEW YEAR PALETTE — midnight blue to gold, with a hint of silver.
// ============================================================================

const _newYearGradient = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [
    Color(0xFF0B1E4F), // deep midnight
    Color(0xFF1B3B8B), // royal blue
    Color(0xFF6E4FBE), // violet night
    Color(0xFFD4AF37), // antique gold
  ],
);
const _cardTextColor = Colors.white;

// SharedPreferences keys.
const _kCountKey = 'ny_ai_poem_count';
const _kDateKey  = 'ny_ai_poem_date'; // yyyy-mm-dd

// ============================================================================
// SCREEN
// ============================================================================

class NewYearPoemScreen extends StatefulWidget {
  const NewYearPoemScreen({super.key});

  @override
  State<NewYearPoemScreen> createState() => _NewYearPoemScreenState();
}

class _NewYearPoemScreenState extends State<NewYearPoemScreen> {
  final _nameCtrl = TextEditingController();
  final _cardKey  = GlobalKey();

  String _tone = _tones.first;
  bool _loading = false;
  String? _poem;
  String? _errorMessage;

  // ---- ad state ----
  RewardedAd? _rewardedAd;
  bool _adLoading = false;

  /// We've granted a courtesy (ad-failed-but-online) generation and are now
  /// waiting for the next ad load before granting another.
  bool _courtesyUsed = false;

  // ---- daily quota ----
  int  _todayCount = 0;
  bool _quotaLoaded = false;

  String get _rewardedAdUnitId => Platform.isIOS
      ? Strings.iosAdmobRewardedId
      : Strings.androidAdmobRewardedId;

  @override
  void initState() {
    super.initState();
    _loadQuota();
    if (!useMock) _loadRewardedAd();
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _rewardedAd?.dispose();
    super.dispose();
  }

  // --------------------------------------------------------------------------
  // QUOTA
  // --------------------------------------------------------------------------

  String get _todayKey {
    final now = DateTime.now();
    final y = now.year.toString().padLeft(4, '0');
    final m = now.month.toString().padLeft(2, '0');
    final d = now.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  Future<void> _loadQuota() async {
    final prefs = await SharedPreferences.getInstance();
    final storedDate = prefs.getString(_kDateKey);
    int count = 0;
    if (storedDate == _todayKey) {
      count = prefs.getInt(_kCountKey) ?? 0;
    } else {
      await prefs.setString(_kDateKey, _todayKey);
      await prefs.setInt(_kCountKey, 0);
    }
    if (!mounted) return;
    setState(() {
      _todayCount = count;
      _quotaLoaded = true;
    });
  }

  Future<void> _incrementQuota() async {
    final prefs = await SharedPreferences.getInstance();
    final next = _todayCount + 1;
    await prefs.setString(_kDateKey, _todayKey);
    await prefs.setInt(_kCountKey, next);
    if (!mounted) return;
    setState(() => _todayCount = next);
  }

  // --------------------------------------------------------------------------
  // CONNECTIVITY
  // --------------------------------------------------------------------------

  Future<bool> _hasInternet() async {
    try {
      final result = await InternetAddress.lookup('google.com')
          .timeout(const Duration(seconds: 4));
      return result.isNotEmpty && result.first.rawAddress.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  // --------------------------------------------------------------------------
  // REWARDED AD
  // --------------------------------------------------------------------------

  void _loadRewardedAd() {
    if (_adLoading || _rewardedAd != null) return;
    _adLoading = true;
    RewardedAd.load(
      adUnitId: _rewardedAdUnitId,
      request: const AdRequest(),
      rewardedAdLoadCallback: RewardedAdLoadCallback(
        onAdLoaded: (ad) {
          _rewardedAd = ad;
          _adLoading  = false;
          if (mounted) setState(() => _courtesyUsed = false);
        },
        onAdFailedToLoad: (err) {
          debugPrint('RewardedAd failed to load: ${err.code} ${err.message}');
          _rewardedAd = null;
          _adLoading  = false;
          if (mounted) setState(() {});
        },
      ),
    );
  }

  Future<bool> _showRewardedAdForEarn() async {
    final ad = _rewardedAd;
    if (ad == null) return false;
    _rewardedAd = null;

    bool earned = false;
    final completer = Completer<bool>();

    ad.fullScreenContentCallback = FullScreenContentCallback(
      onAdDismissedFullScreenContent: (ad) {
        ad.dispose();
        _loadRewardedAd();
        if (!completer.isCompleted) completer.complete(earned);
      },
      onAdFailedToShowFullScreenContent: (ad, err) {
        debugPrint('RewardedAd show failed: ${err.message}');
        ad.dispose();
        _loadRewardedAd();
        if (!completer.isCompleted) completer.complete(false);
      },
    );

    ad.show(onUserEarnedReward: (_, _) {
      earned = true;
    });

    return completer.future;
  }

  // --------------------------------------------------------------------------
  // GENERATE
  // --------------------------------------------------------------------------

  Future<void> _generate() async {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _errorMessage = "Please enter a name first.");
      return;
    }
    if (_todayCount >= dailyLimit) {
      setState(() => _errorMessage =
          "You've already generated $dailyLimit poems today. Come back tomorrow!");
      return;
    }

    setState(() => _errorMessage = null);

    if (useMock) {
      await _runGenerationFlow(name: name, tone: _tone);
      return;
    }

    setState(() => _loading = true);
    final online = await _hasInternet();
    if (!online) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorMessage =
            "No internet connection. Please connect and try again.";
      });
      return;
    }

    if (_rewardedAd != null) {
      setState(() => _loading = false);
      final earned = await _showRewardedAdForEarn();
      if (!earned) {
        if (!mounted) return;
        setState(() => _errorMessage =
            "Ad was closed before finishing. Please watch the full ad to generate.");
        return;
      }
      await _runGenerationFlow(name: name, tone: _tone);
      return;
    }

    // Ad not ready — give one courtesy generation per load-fail window.
    _loadRewardedAd();
    if (!_courtesyUsed) {
      _courtesyUsed = true;
      await _runGenerationFlow(name: name, tone: _tone);
      return;
    }

    if (!mounted) return;
    setState(() {
      _loading = false;
      _errorMessage =
          "The reward ad is still loading. Please wait a few seconds and tap Generate again.";
    });
  }

  Future<void> _runGenerationFlow({
    required String name,
    required String tone,
  }) async {
    setState(() {
      _loading = true;
      _poem = null;
      _errorMessage = null;
    });
    try {
      final result = useMock
          ? await _mockPoem(name: name, tone: tone)
          : await _fetchPoem(name: name, tone: tone);
      if (!mounted) return;
      setState(() => _poem = result);
      await _incrementQuota();
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = _friendlyError(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _share() async {
    if (_poem == null) return;
    try {
      final boundary =
          _cardKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) return;

      final image = await boundary.toImage(pixelRatio: 3.0);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) return;
      final bytes = byteData.buffer.asUint8List();

      final tempDir = await getTemporaryDirectory();
      final file = File(
          '${tempDir.path}/new_year_poem_${DateTime.now().millisecondsSinceEpoch}.png');
      await file.writeAsBytes(bytes);

      // iPad popover anchor.
      if (!mounted) return;
      final mqSize = MediaQuery.of(context).size;
      final origin = Rect.fromCenter(
        center: Offset(mqSize.width / 2, mqSize.height / 2),
        width: 1,
        height: 1,
      );

      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path, name: 'new-year-poem.png')],
          text: 'Happy New Year wishes ✨',
          sharePositionOrigin: origin,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not share the card: $e')),
      );
    }
  }

  // --------------------------------------------------------------------------
  // BUILD
  // --------------------------------------------------------------------------

  String get _generateLabel {
    if (_loading) return "Working…";
    if (_todayCount >= dailyLimit) return "Come back tomorrow";
    if (useMock) return "Generate Poem";
    if (_rewardedAd != null) return "Watch ad → Generate";
    if (!_courtesyUsed) return "Generate Poem";
    return "Loading ad…";
  }

  bool get _generateEnabled {
    if (_loading) return false;
    if (!_quotaLoaded) return false;
    if (_todayCount >= dailyLimit) return false;
    if (useMock) return true;
    if (_rewardedAd != null) return true;
    if (!_courtesyUsed) return true;
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text("AI New Year Poem"),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _QuotaPill(
                used: _todayCount,
                limit: dailyLimit,
                visible: _quotaLoaded,
              ),
              const SizedBox(height: 12),

              TextField(
                controller: _nameCtrl,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(
                  labelText: "Who is this poem for?",
                  hintText: "e.g. Priya, Mom, My Team",
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.person_outline),
                ),
                onSubmitted: (_) => _generate(),
              ),
              const SizedBox(height: 16),

              Align(
                alignment: Alignment.centerLeft,
                child: Text("Pick a tone", style: theme.textTheme.titleSmall),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: _tones.map((t) {
                  return ChoiceChip(
                    label: Text(t),
                    selected: _tone == t,
                    onSelected: (_) => setState(() => _tone = t),
                  );
                }).toList(),
              ),
              const SizedBox(height: 20),

              FilledButton.icon(
                onPressed: _generateEnabled ? _generate : null,
                icon: _loading
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : Icon(useMock || _rewardedAd != null
                        ? Icons.auto_awesome
                        : Icons.hourglass_bottom),
                label: Text(_generateLabel),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  backgroundColor: const Color(0xFF1B3B8B),
                  foregroundColor: Colors.white,
                ),
              ),

              if (_errorMessage != null) ...[
                const SizedBox(height: 16),
                _ErrorBanner(message: _errorMessage!),
              ],

              const SizedBox(height: 24),

              if (_poem != null) ...[
                RepaintBoundary(
                  key: _cardKey,
                  child: _PoemCard(
                    poem: _poem!,
                    name: _nameCtrl.text.trim(),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _generateEnabled ? _generate : null,
                        icon: const Icon(Icons.refresh),
                        label: const Text("Regenerate"),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _share,
                        icon: const Icon(Icons.share),
                        label: const Text("Share"),
                      ),
                    ),
                  ],
                ),
              ],

              if (useMock) ...[
                const SizedBox(height: 24),
                _MockBadge(),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// WIDGETS
// ============================================================================

class _QuotaPill extends StatelessWidget {
  const _QuotaPill({
    required this.used,
    required this.limit,
    required this.visible,
  });
  final int used;
  final int limit;
  final bool visible;

  @override
  Widget build(BuildContext context) {
    if (!visible) return const SizedBox(height: 32);
    final exhausted = used >= limit;
    return Align(
      alignment: Alignment.centerRight,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: exhausted
              ? const Color(0xFFFDECEC)
              : const Color(0xFFE7EEFF),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: exhausted
                ? const Color(0xFFE4A3A3)
                : const Color(0xFF8DA3DA),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              exhausted ? Icons.hourglass_empty : Icons.auto_awesome,
              size: 14,
              color: exhausted
                  ? const Color(0xFF9B2C2C)
                  : const Color(0xFF1B3B8B),
            ),
            const SizedBox(width: 6),
            Text(
              exhausted
                  ? "Daily limit reached"
                  : "Today: $used / $limit",
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: exhausted
                    ? const Color(0xFF9B2C2C)
                    : const Color(0xFF1B3B8B),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PoemCard extends StatelessWidget {
  const _PoemCard({required this.poem, required this.name});
  final String poem;
  final String name;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        gradient: _newYearGradient,
        borderRadius: BorderRadius.circular(20),
        boxShadow: const [
          BoxShadow(
            color: Color(0x33000000),
            blurRadius: 12,
            offset: Offset(0, 4),
          ),
        ],
      ),
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          const Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text("🎆", style: TextStyle(fontSize: 26)),
              SizedBox(width: 8),
              Text(
                "Happy New Year",
                style: TextStyle(
                  color: _cardTextColor,
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.5,
                ),
              ),
              SizedBox(width: 8),
              Text("🎉", style: TextStyle(fontSize: 26)),
            ],
          ),
          if (name.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              "— for $name —",
              style: const TextStyle(
                color: Color(0xFFFFE8B5),
                fontSize: 14,
                fontStyle: FontStyle.italic,
              ),
            ),
          ],
          const SizedBox(height: 18),
          Text(
            poem,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: _cardTextColor,
              fontSize: 16,
              height: 1.55,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 18),
          const Text(
            "— Cheers to the year ahead —",
            style: TextStyle(
              color: Color(0xFFFFE8B5),
              fontSize: 13,
              fontStyle: FontStyle.italic,
            ),
          ),
        ],
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message});
  final String message;
  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFFDECEC),
        border: Border.all(color: const Color(0xFFE4A3A3)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          const Icon(Icons.error_outline, color: Color(0xFF9B2C2C)),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(color: Color(0xFF9B2C2C)),
            ),
          ),
        ],
      ),
    );
  }
}

class _MockBadge extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF5D7),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE2B74D)),
      ),
      child: const Row(
        children: [
          Icon(Icons.science_outlined, size: 18, color: Color(0xFF8A6A1D)),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              "Mock mode is ON — no ad, no network, canned poem. "
              "Set useMock=false and pass APP_TOKEN via --dart-define to go live.",
              style: TextStyle(fontSize: 12, color: Color(0xFF8A6A1D)),
            ),
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// NETWORK + MOCK
// ============================================================================

Future<String> _fetchPoem({required String name, required String tone}) async {
  final response = await http
      .post(
        Uri.parse(workerUrl),
        headers: <String, String>{
          'Content-Type': 'application/json',
          'x-app-token': appToken,
        },
        body: jsonEncode(<String, String>{
          'name': name,
          'tone': tone,
          'occasion': occasion,
        }),
      )
      .timeout(const Duration(seconds: 30));

  if (response.statusCode == 401 || response.statusCode == 403) {
    throw _AiError(
      "Authorization failed. The app token may be wrong or the Worker secret "
      "isn't set.",
    );
  }
  if (response.statusCode == 429) {
    throw _AiError("Too many requests right now. Please try again in a moment.");
  }
  if (response.statusCode >= 500) {
    throw _AiError("Server error (${response.statusCode}). Try again shortly.");
  }
  if (response.statusCode != 200) {
    throw _AiError("Unexpected response (${response.statusCode}).");
  }

  final decoded = jsonDecode(response.body) as Map<String, dynamic>;
  final poem = (decoded['poem'] ?? decoded['text'] ?? '').toString().trim();
  if (poem.isEmpty) {
    throw _AiError("The AI returned an empty response. Please try again.");
  }
  return poem;
}

Future<String> _mockPoem({required String name, required String tone}) async {
  await Future.delayed(const Duration(milliseconds: 900));
  switch (tone) {
    case 'Funny':
      return "Dear $name, as midnight's bell starts to chime,\n"
          "and I attempt to dance in time,\n"
          "may your resolutions last at least a week —\n"
          "and the hangover tomorrow be meek!";
    case 'Romantic':
      return "$name, under fireworks of silver and gold,\n"
          "I'm thankful for the story we hold.\n"
          "Here's to one more year, hand in hand,\n"
          "writing love letters that will forever stand. ✨";
    case 'Formal':
      return "Dear $name,\n"
          "As we welcome the New Year, please accept my warmest\n"
          "wishes for a year filled with success, good health,\n"
          "and continued prosperity for you and your family.";
    case 'Heartfelt':
    default:
      return "$name, as one year closes and another begins,\n"
          "I'm grateful for every memory we've made.\n"
          "May the coming year bring you more laughter,\n"
          "more love, and more moments that light up your sky. 🎆";
  }
}

class _AiError implements Exception {
  _AiError(this.message);
  final String message;
  @override
  String toString() => message;
}

String _friendlyError(Object e) {
  if (e is _AiError) return e.message;
  if (e is SocketException) return "No internet connection. Please try again.";
  if (e is TimeoutException) return "The request timed out. Please retry.";
  return "Something went wrong: $e";
}
