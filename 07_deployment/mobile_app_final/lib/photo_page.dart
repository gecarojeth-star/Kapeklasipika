// photo_page.dart  (DEV copy, two-class model)
// ----------------
// Take or choose photos of ONE green coffee bean each and see whether each is Premium or
// Defect (or unusual / not a coffee bean at all).
//
// Screen layout (top to bottom):
//   app bar (logo, name, tips button)
//   photo card        -> empty state / photo / "Analyzing 3 of 8..." overlay
//   result card       -> class, confidence, animated probability bars, file name
//   scans row         -> no thumbnails (removed in DEV). "See all" opens every scan grouped by batch; "Log" shows the
//                        results log (copy as CSV); the bin icon clears everything.
//                        Kept in memory only: nothing is saved, closing the app clears it.
//   bottom bar        -> Take photo | Upload (upload lets you pick several photos at once)
//
// A "batch" is one pick action: one camera photo, or all photos chosen in one upload.
//
// DEV change (demo fix): when the not-a-bean check fires, the result card says "Not recognized as
// a coffee bean" and shows NO class bars (removed completely). The CSV log is unchanged:
// "result" is still the closest class and "warning" says whether the check fired.
// A "Bean check" meter shows the not-a-bean score itself (line in the middle = the limit).

import 'dart:typed_data';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData, PlatformException;
import 'package:image_picker/image_picker.dart';

import 'classifier.dart';
import 'look.dart';

/// One pick action: a camera photo, or every photo chosen in one upload.
class Batch {
  final int number; // 1, 2, 3... as shown to the user
  final String source; // 'upload', 'camera' or 'recovered'
  final DateTime startedAt;
  int done = 0; // photos analyzed so far
  Batch(this.number, this.source, this.startedAt);
}

/// One finished scan: the photo, where it came from, and what the model said.
class Scan {
  final int id; // 1, 2, 3... in the order analyzed
  final Uint8List bytes;
  final Prediction prediction;
  final Batch batch;
  final String fileName;
  final DateTime time;
  Scan(this.id, this.bytes, this.prediction, this.batch, this.fileName, this.time);
}

/// 20:36 -> "8:36 PM"
String clockTime(DateTime t) {
  final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final m = t.minute.toString().padLeft(2, '0');
  return '$h:$m ${t.hour < 12 ? 'AM' : 'PM'}';
}

/// The picker names its shrunken copies "scaled_<name>"; show the original name.
String cleanName(String name) => name.startsWith('scaled_') ? name.substring(7) : name;

String sourceName(String s) => s == 'camera' ? 'Camera' : (s == 'upload' ? 'Upload' : 'Recovered');

/// "Premium 95.5%", or "Not recognized as a coffee bean" when the not-a-bean check fired.
String resultText(Prediction p) => p.isBean
    ? '${displayName(p.label)} ${(p.confidence * 100).toStringAsFixed(1)}%'
    : 'Not recognized as a coffee bean';

/// Results log as CSV text, oldest scan first.
String buildCsv(List<Scan> newestFirst, List<String> labels) {
  String q(String v) =>
      (v.contains(',') || v.contains('"') || v.contains('\n')) ? '"${v.replaceAll('"', '""')}"' : v;
  final lines = <String>[
    [
      'scan', 'batch', 'source', 'file', 'time', 'result', 'confidence',
      for (final l in labels) 'p_$l',
      'not_bean_ratio', 'warning', 'low_confidence', 'seconds',
    ].join(','),
  ];
  for (final s in newestFirst.reversed) {
    final p = s.prediction;
    lines.add([
      '${s.id}',
      '${s.batch.number}',
      s.batch.source,
      q(s.fileName),
      s.time.toIso8601String().substring(0, 19),
      p.label,
      p.confidence.toStringAsFixed(4),
      for (final l in labels) (p.probabilities[l] ?? 0).toStringAsFixed(4),
      p.anomalyRatio?.toStringAsFixed(3) ?? '',
      p.isBean ? 'no' : 'yes',
      (p.isBean && p.confidence < kLowConfidence) ? 'yes' : 'no',
      (p.elapsed.inMilliseconds / 1000).toStringAsFixed(2),
    ].join(','));
  }
  return lines.join('\n');
}

/// "Upload: n = 11, mean 0.72 s (range 0.46-1.42 s)"
String timingLine(String what, Iterable<Scan> scans) {
  final t = scans.map((s) => s.prediction.elapsed.inMilliseconds / 1000).toList();
  if (t.isEmpty) return '$what: none yet';
  final mean = t.reduce((a, b) => a + b) / t.length;
  t.sort();
  return '$what: n = ${t.length}, mean ${mean.toStringAsFixed(2)} s '
      '(range ${t.first.toStringAsFixed(2)}–${t.last.toStringAsFixed(2)} s)';
}

class PhotoPage extends StatefulWidget {
  final BeanClassifier? classifier; // null while the model is still loading
  final String? loadError;
  const PhotoPage({super.key, required this.classifier, this.loadError});

  @override
  State<PhotoPage> createState() => _PhotoPageState();
}

class _PhotoPageState extends State<PhotoPage> {

  final _picker = ImagePicker();
  BeanClassifier? get _classifier => widget.classifier;
  Scan? _current; // the scan whose result is shown
  final List<Scan> _history = []; // every scan, newest first
  final List<Batch> _batches = []; // newest first
  Uint8List? _pendingPhoto; // photo being analyzed right now
  String? _error;
  bool _busy = false;
  int _nextScan = 1;
  int _nextBatch = 1;
  int _batchIndex = 0; // "Analyzing 3 of 8": 3
  int _batchTotal = 0; //                     8

  bool _picking = false; // the camera or gallery is open
  XFile? _recovered; // photo recovered after Android closed the app (see below)

  @override
  void initState() {
    super.initState();
    _recoverLostPhoto();
  }

  @override
  void didUpdateWidget(PhotoPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The model finished loading after a photo was recovered: classify it now.
    if (oldWidget.classifier == null && widget.classifier != null && _recovered != null) {
      final file = _recovered!;
      _recovered = null;
      _runBatch('recovered', [file]);
    }
  }

  /// On low-memory phones Android may close this app while the camera app is open.
  /// When the user comes back the app restarts, and the photo would be lost. image_picker
  /// keeps it for us; fetch it here so the scan continues instead of silently vanishing.
  Future<void> _recoverLostPhoto() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      final lost = await _picker.retrieveLostData();
      if (lost.isEmpty || lost.file == null) return;
      if (!mounted) return;
      if (_classifier != null) {
        _runBatch('recovered', [lost.file!]);
      } else {
        _recovered = lost.file; // classified in didUpdateWidget once the model is ready
      }
    } catch (_) {
      // Nothing to recover, or it could not be read: just start normally.
    }
  }

  Future<void> _pickAndClassify(ImageSource source) async {
    if (_classifier == null || _busy || _picking) return;
    setState(() {
      _picking = true; // disables both buttons, so a double tap can't open the camera twice
      _error = null;
    });

    var files = <XFile>[];
    try {
      // Ask the picker for small images (max 1024 px). A full-size camera photo can be
      // 12-50 megapixels, which is slow to decode and can run the phone out of memory.
      if (source == ImageSource.camera) {
        final shot = await _picker.pickImage(
            source: ImageSource.camera, maxWidth: 1024, maxHeight: 1024, imageQuality: 95);
        if (shot != null) files = [shot];
      } else {
        files = await _picker.pickMultiImage(maxWidth: 1024, maxHeight: 1024, imageQuality: 95);
      }
    } on PlatformException catch (e) {
      _showError(e.code.contains('access_denied')
          ? 'KapeKlasipika needs permission to use the camera or photos. '
              'Allow it in your phone settings, then try again.'
          : 'Could not open the ${source == ImageSource.camera ? 'camera' : 'gallery'}: '
              '${e.message ?? e.code}');
    } catch (e) {
      _showError('Could not read the photo: $e');
    } finally {
      if (mounted) setState(() => _picking = false);
    }
    if (files.isNotEmpty && mounted) {
      await _runBatch(source == ImageSource.camera ? 'camera' : 'upload', files);
    }
  }

  /// Analyzes the photos of one batch one after another.
  Future<void> _runBatch(String source, List<XFile> files) async {
    final classifier = _classifier;
    if (classifier == null || _busy) return;
    final batch = Batch(_nextBatch++, source, DateTime.now());
    var failed = 0;
    String? lastProblem;
    setState(() {
      _batches.insert(0, batch);
      _busy = true;
      _error = null;
      _batchIndex = 0;
      _batchTotal = files.length;
    });

    for (var i = 0; i < files.length; i++) {
      final file = files[i];
      try {
        final bytes = await file.readAsBytes();
        if (!mounted) return;
        setState(() {
          _pendingPhoto = bytes;
          _batchIndex = i + 1;
        });
        final prediction = await classifier.classifyBytes(bytes);
        if (!mounted) return;
        final id = _nextScan++;
        final name = source == 'camera' ? 'Camera photo $id' : cleanName(file.name);
        final scan = Scan(id, bytes, prediction, batch, name, DateTime.now());
        setState(() {
          batch.done++;
          _current = scan;
          _history.insert(0, scan);
        });
      } catch (e) {
        failed++;
        lastProblem = '$e';
      }
    }
    if (!mounted) return;

    setState(() {
      _busy = false;
      _pendingPhoto = null;
      _batchIndex = 0;
      _batchTotal = 0;
      if (batch.done == 0) _batches.remove(batch);
      if (failed > 0 && batch.done == 0) {
        _error = 'Could not classify ${files.length == 1 ? 'this photo' : 'these photos'}: $lastProblem';
      }
    });
    if (failed > 0 && batch.done > 0 && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('$failed of ${files.length} photos could not be read and were skipped.')));
    }
  }

  void _showError(String message) {
    if (mounted) setState(() => _error = message);
  }

  /// Bin icon next to Recent scans: asks first, then removes every scan and the log.
  Future<void> _confirmClear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear all scans?'),
        content: const Text('This removes every scan, the current result and the results log. '
            'Copy the log first if you still need it.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Clear')),
        ],
      ),
    );
    if (ok == true && mounted) {
      setState(() {
        _history.clear();
        _batches.clear();
        _current = null;
        _error = null;
        _nextScan = 1;
        _nextBatch = 1;
      });
    }
  }

  Future<void> _openAll() async {
    final picked = await Navigator.push<Scan>(
      context,
      MaterialPageRoute(
        builder: (_) => _AllScansPage(scans: _history, batches: _batches, currentId: _current?.id),
      ),
    );
    if (picked != null && mounted) setState(() => _current = picked);
  }

  void _openLog() {
    final labels = _classifier?.labels ?? const <String>[];
    Navigator.push<void>(
      context,
      MaterialPageRoute(builder: (_) => _LogPage(scans: List.of(_history), labels: labels)),
    );
  }

  void _showTips() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => const _TipsSheet(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ready = _classifier != null && !_busy && !_picking;
    final shownPhoto = _pendingPhoto ?? _current?.bytes;
    final busyText = _batchTotal > 1 ? 'Analyzing $_batchIndex of $_batchTotal...' : 'Analyzing...';

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        title: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.asset('assets/icon/icon.png', width: 32, height: 32),
            ),
            const SizedBox(width: 12),
            const Text('KapeKlasipika', style: TextStyle(fontWeight: FontWeight.w600)),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Photo tips',
            icon: const Icon(Icons.info_outline),
            onPressed: _showTips,
          ),
        ],
      ),
      body: SafeArea(
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          children: [
            _PhotoCard(photo: shownPhoto, busy: _busy, busyText: busyText),
            const SizedBox(height: 16),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 350),
              switchInCurve: Curves.easeOutCubic,
              transitionBuilder: (child, animation) => FadeTransition(
                opacity: animation,
                child: SlideTransition(
                  position: Tween(begin: const Offset(0, 0.06), end: Offset.zero).animate(animation),
                  child: child,
                ),
              ),
              child: _buildStatus(context),
            ),
            if (_history.isNotEmpty) ...[
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(
                    child: Text('Scans (${_history.length})',
                        style: Theme.of(context).textTheme.titleSmall),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: _busy ? null : _openAll,
                    child: const Text('See all'),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    onPressed: _busy ? null : _openLog,
                    child: const Text('Log'),
                  ),
                  IconButton(
                    tooltip: 'Clear all scans',
                    visualDensity: VisualDensity.compact,
                    onPressed: _busy ? null : _confirmClear,
                    icon: const Icon(Icons.delete_outline, size: 20),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                  onPressed: ready ? () => _pickAndClassify(ImageSource.camera) : null,
                  icon: const Icon(Icons.photo_camera_outlined),
                  label: const Text('Take photo'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                  onPressed: ready ? () => _pickAndClassify(ImageSource.gallery) : null,
                  icon: const Icon(Icons.photo_library_outlined),
                  label: const Text('Upload'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// What goes under the photo: loading, error, result, or nothing.
  Widget _buildStatus(BuildContext context) {
    final error = _error ?? widget.loadError;
    if (error != null) {
      return _MessageCard(
        key: const ValueKey('error'),
        icon: Icons.error_outline,
        color: Theme.of(context).colorScheme.error,
        text: error,
      );
    }
    if (_classifier == null) {
      return const _MessageCard(
        key: ValueKey('loading'),
        icon: Icons.hourglass_top,
        text: 'Loading model...',
      );
    }
    if (_busy) {
      return const SizedBox(key: ValueKey('busy'), height: 0);
    }
    final scan = _current;
    if (scan == null) {
      return const SizedBox(key: ValueKey('none'), height: 0);
    }
    return _ResultCard(key: ValueKey(scan.id), scan: scan);
  }
}

// ---------------------------------------------------------------------------
// Photo card
// ---------------------------------------------------------------------------
class _PhotoCard extends StatelessWidget {
  final Uint8List? photo;
  final bool busy;
  final String busyText;
  const _PhotoCard({required this.photo, required this.busy, required this.busyText});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AspectRatio(
      aspectRatio: 4 / 3,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: Container(
          color: scheme.surfaceContainerHighest,
          child: Stack(
            fit: StackFit.expand,
            children: [
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 300),
                // Make the photo fill the whole card while cross-fading.
                layoutBuilder: (current, previous) => Stack(
                  fit: StackFit.expand,
                  children: [...previous, if (current != null) current],
                ),
                child: photo == null
                    ? const _EmptyState(key: ValueKey('empty'))
                    : Image.memory(photo!, key: ValueKey(photo.hashCode), fit: BoxFit.cover, gaplessPlayback: true),
              ),
              AnimatedOpacity(
                opacity: busy ? 1 : 0,
                duration: const Duration(milliseconds: 200),
                child: IgnorePointer(
                  child: Container(
                    color: Colors.black.withValues(alpha: 0.45),
                    alignment: Alignment.center,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(color: Colors.white),
                        const SizedBox(height: 12),
                        Text(busyText, style: const TextStyle(color: Colors.white, fontSize: 16)),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.center_focus_weak, size: 56, color: theme.colorScheme.primary),
            const SizedBox(height: 12),
            Text('Take or upload photos of green beans, one bean per photo',
                textAlign: TextAlign.center, style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text('Use a plain background and good light.',
                textAlign: TextAlign.center, style: theme.textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text('Works offline. Nothing leaves your phone.',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Result card
// ---------------------------------------------------------------------------
class _ResultCard extends StatelessWidget {
  final Scan scan;
  const _ResultCard({super.key, required this.scan});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final prediction = scan.prediction;
    final notBean = !prediction.isBean;
    final color = notBean ? kNotBeanColor : classColor(prediction.label);
    final isDefect = prediction.label == 'defect';
    final unsure = !notBean && prediction.confidence < kLowConfidence;
    final seconds = prediction.elapsed.inMilliseconds / 1000;
    final small = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);

    return Card(
      elevation: 0,
      color: theme.colorScheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: color.withValues(alpha: 0.35)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  radius: 22,
                  backgroundColor: color.withValues(alpha: 0.15),
                  child: Icon(
                      notBean
                          ? Icons.help_outline
                          : (isDefect ? Icons.warning_amber_rounded : Icons.check_rounded),
                      color: color),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(notBean ? 'Not recognized as a coffee bean' : displayName(prediction.label),
                      style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w600)),
                ),
                if (!notBean)
                  Text('${(prediction.confidence * 100).toStringAsFixed(1)}%',
                      style: theme.textTheme.titleLarge?.copyWith(color: color, fontWeight: FontWeight.w700)),
              ],
            ),
            const SizedBox(height: 8),
            Text(
                notBean
                    ? 'This photo looks too different from the beans the model learned from '
                        '(${prediction.anomalyRatio!.toStringAsFixed(1)}x the limit). It may not be a coffee '
                        'bean, or the background or light may be unfamiliar. Check it by hand; if it is a '
                        'bean, retake it on plain paper in good light.'
                    : (kClassDescriptions[prediction.label] ?? ''),
                style: theme.textTheme.bodyMedium),
            if (unsure) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Icon(Icons.camera_alt_outlined, color: theme.colorScheme.onErrorContainer),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text('Low confidence. Retake the photo with better light and a plain background.',
                          style: TextStyle(color: theme.colorScheme.onErrorContainer)),
                    ),
                  ],
                ),
              ),
            ],
            if (prediction.anomalyRatio != null) ...[
              const SizedBox(height: 12),
              _BeanCheckBar(ratio: prediction.anomalyRatio!),
            ],
            const Divider(height: 28),
            // DEV change: no class bars when the photo is not recognized (nothing to show as a verdict).
            if (!notBean)
              Column(
                children: [for (final e in prediction.ranked) _ProbabilityBar(label: e.key, value: e.value)],
              ),
            const SizedBox(height: 8),
            Text('Analyzed on-device in ${seconds.toStringAsFixed(2)} s', style: small),
            const SizedBox(height: 2),
            Text('${scan.fileName} · ${sourceName(scan.batch.source)}, batch ${scan.batch.number}',
                maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
          ],
        ),
      ),
    );
  }
}

/// "Bean check" meter: the not-a-bean score on a 0-2x scale. The line in the middle is the limit
/// (1.0x): below it the photo looks like the beans the model learned from, past it it does not.
class _BeanCheckBar extends StatelessWidget {
  final double ratio;
  const _BeanCheckBar({required this.ratio});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ok = ratio <= 1.0;
    final color = ok ? classColor('premium') : kNotBeanColor;
    final fill = (ratio / 2).clamp(0.0, 1.0).toDouble();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const SizedBox(width: 92, child: Text('Bean check')),
            Expanded(
              child: SizedBox(
                height: 16,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    TweenAnimationBuilder<double>(
                      tween: Tween(begin: 0, end: fill),
                      duration: const Duration(milliseconds: 700),
                      curve: Curves.easeOutCubic,
                      builder: (context, v, _) => ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: LinearProgressIndicator(
                          value: v,
                          minHeight: 10,
                          color: color,
                          backgroundColor: color.withValues(alpha: 0.12),
                        ),
                      ),
                    ),
                    Container(width: 2, height: 16, color: theme.colorScheme.onSurface),
                  ],
                ),
              ),
            ),
            SizedBox(
              width: 60,
              child: Text('${ratio.toStringAsFixed(1)}×', textAlign: TextAlign.right),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          ok
              ? 'Below the line: looks like the beans the model learned from.'
              : 'Past the line: not recognized as a coffee bean.',
          style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

class _ProbabilityBar extends StatelessWidget {
  final String label;
  final double value;
  const _ProbabilityBar({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final color = classColor(label);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          SizedBox(width: 92, child: Text(displayName(label))),
          Expanded(
            // The bar grows from 0 to its value when the result appears.
            child: TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: value),
              duration: const Duration(milliseconds: 700),
              curve: Curves.easeOutCubic,
              builder: (context, v, _) => ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(
                  value: v,
                  minHeight: 10,
                  color: color,
                  backgroundColor: color.withValues(alpha: 0.12),
                ),
              ),
            ),
          ),
          SizedBox(
            width: 60,
            child: Text('${(value * 100).toStringAsFixed(1)}%', textAlign: TextAlign.right),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// "See all": every scan, grouped by batch, newest batch first
// ---------------------------------------------------------------------------
class _AllScansPage extends StatelessWidget {
  final List<Scan> scans; // newest first
  final List<Batch> batches; // newest first
  final int? currentId;
  const _AllScansPage({required this.scans, required this.batches, required this.currentId});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text('All scans (${scans.length})')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
        children: [
          for (final b in batches) ...[
            Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 8),
              child: Text(
                'Batch ${b.number} · ${sourceName(b.source)} · '
                '${b.done} photo${b.done == 1 ? '' : 's'} · ${clockTime(b.startedAt)}',
                style: theme.textTheme.titleSmall,
              ),
            ),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                // Inside a batch: the order the photos were analyzed.
                for (final s in scans.where((s) => identical(s.batch, b)).toList().reversed)
                  _HistoryTile(
                    scan: s,
                    selected: s.id == currentId,
                    onTap: () => Navigator.pop(context, s),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Results log: one row per scan, timing summary, copy as CSV
// ---------------------------------------------------------------------------
class _LogPage extends StatelessWidget {
  final List<Scan> scans; // newest first
  final List<String> labels;
  const _LogPage({required this.scans, required this.labels});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final warnings = scans.where((s) => !s.prediction.isBean).length;
    final small = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);

    return Scaffold(
      appBar: AppBar(title: const Text('Results log')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
        children: [
          Card(
            elevation: 0,
            color: theme.colorScheme.surfaceContainerLow,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('${scans.length} scans · $warnings not recognized', style: theme.textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Text(timingLine('Upload', scans.where((s) => s.batch.source == 'upload'))),
                  Text(timingLine('Camera', scans.where((s) => s.batch.source == 'camera'))),
                  const SizedBox(height: 8),
                  Text('Kept in memory only. Closing the app or Clear removes it.', style: small),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: scans.isEmpty
                ? null
                : () async {
                    await Clipboard.setData(ClipboardData(text: buildCsv(scans, labels)));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                        content: Text('Log copied as CSV. Paste it into a chat, a note or Google Sheets.')));
                  },
            icon: const Icon(Icons.copy),
            label: const Text('Copy log (CSV)'),
          ),
          const SizedBox(height: 12),
          for (final s in scans)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Text('#${s.id}', style: theme.textTheme.titleSmall),
              title: Text(s.fileName, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                '${resultText(s.prediction)}'
                ' · ratio ${s.prediction.anomalyRatio?.toStringAsFixed(2) ?? '-'}'
                ' · ${(s.prediction.elapsed.inMilliseconds / 1000).toStringAsFixed(2)} s'
                ' · ${sourceName(s.batch.source)} ${s.batch.number}',
              ),
              trailing: s.prediction.isBean ? null : const Icon(Icons.help_outline, color: kNotBeanColor),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Small pieces
// ---------------------------------------------------------------------------
class _HistoryTile extends StatelessWidget {
  final Scan scan;
  final bool selected;
  final VoidCallback? onTap;
  const _HistoryTile({required this.scan, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final notBean = !scan.prediction.isBean;
    final color = notBean ? kNotBeanColor : classColor(scan.prediction.label);
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: 76,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: 76,
              height: 76,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: selected ? color : Colors.transparent, width: 3),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(11),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.memory(scan.bytes, fit: BoxFit.cover, cacheWidth: 200),
                    Align(
                      alignment: Alignment.bottomCenter,
                      child: Container(
                        width: double.infinity,
                        color: color.withValues(alpha: 0.85),
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(notBean ? 'Unusual' : displayName(scan.prediction.label),
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 3),
            Text(scan.fileName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 10)),
          ],
        ),
      ),
    );
  }
}

class _MessageCard extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color? color;
  const _MessageCard({super.key, required this.icon, required this.text, this.color});

  @override
  Widget build(BuildContext context) {
    final c = color ?? Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Icon(icon, color: c),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: TextStyle(color: c))),
        ],
      ),
    );
  }
}

class _TipsSheet extends StatelessWidget {
  const _TipsSheet();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const tips = [
      (Icons.filter_1, 'One green (unroasted) bean per photo, in the center'),
      (Icons.crop_square, 'Plain, light background (paper works well)'),
      (Icons.texture, 'Avoid dark, green or patterned backgrounds'),
      (Icons.wb_sunny_outlined, 'Even light, no strong shadows'),
      (Icons.zoom_in, 'Hold the phone close so the bean fills about half the frame'),
    ];
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('For best results', style: theme.textTheme.titleLarge),
            const SizedBox(height: 12),
            for (final (icon, text) in tips)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(icon, color: theme.colorScheme.primary),
                title: Text(text),
              ),
            const SizedBox(height: 8),
            Text(
              'KapeKlasipika supports sorting decisions; it does not replace a trained sorter. '
              'It only knows green Arabica beans; anything that looks too different is shown as '
              '"Not recognized as a coffee bean". Check those by hand.',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
