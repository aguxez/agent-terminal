/// The on-device transcription models Settings can download (decision AF).
library;

final class ModelFile {
  const ModelFile(this.name, {required this.bytes, required this.sha256});

  final String name;
  final int bytes;

  /// Hex digest the downloaded file must match before the model counts as ready.
  final String sha256;
}

final class VoiceModel {
  const VoiceModel({
    required this.id,
    required this.name,
    required this.detail,
    required this.base,
    required this.files,
  });

  /// Folder name on the phone.
  final String id;
  final String name;

  /// The one line a tap on the name swaps in.
  final String detail;

  /// Where [files] are fetched from, pinned to one revision.
  final Uri base;
  final List<ModelFile> files;

  int get bytes => files.fold(0, (sum, f) => sum + f.bytes);

  Uri urlOf(ModelFile file) => base.resolve(file.name);
}

/// NVIDIA's Parakeet TDT 0.6B v3 as sherpa-onnx packs it (int8), at a fixed
/// Hugging Face revision so the digests below stay true.
final parakeet = VoiceModel(
  id: 'parakeet',
  name: 'Parakeet',
  detail: 'TDT 0.6B v3 · 25 languages',
  base: Uri.parse(
    'https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/'
    'resolve/ed5d745623472f97cfc2e6c2916ee248798fc5a8/',
  ),
  files: const [
    ModelFile(
      'encoder.int8.onnx',
      bytes: 652282294,
      sha256: '1afbe69c1ffdabee94755f42e4daf1d93549131a3da11356bda84fcef0f2c479',
    ),
    ModelFile(
      'decoder.int8.onnx',
      bytes: 11845274,
      sha256: '0222a86147299d4dee90edf95b6d13827edb42ad8b7c9cf0b2582f030937c0b5',
    ),
    ModelFile(
      'joiner.int8.onnx',
      bytes: 6355277,
      sha256: 'cbd02f3696e9944970111fb439d9c3fd365a80374565f13f2b9c7007d253fc98',
    ),
    ModelFile(
      'tokens.txt',
      bytes: 93939,
      sha256: 'd58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d',
    ),
  ],
);

/// Every model Settings lists; one for now.
final voiceModels = [parakeet];
