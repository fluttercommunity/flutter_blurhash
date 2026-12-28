import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_blurhash/flutter_blurhash.dart';
import 'package:flutter_test/flutter_test.dart';

int _maxChannelError(Uint8List a, Uint8List b) {
  expect(a.length, equals(b.length));
  int maxErr = 0;
  for (int i = 0; i < a.length; i++) {
    final diff = (a[i] - b[i]).abs();
    if (diff > maxErr) maxErr = diff;
  }
  return maxErr;
}

double _psnr(Uint8List a, Uint8List b) {
  double sse = 0;
  for (int i = 0; i < a.length; i++) {
    final d = a[i] - b[i];
    sse += d * d;
  }
  if (sse == 0) return double.infinity;
  final mse = sse / a.length;
  return 10 * math.log(255 * 255 / mse) / math.ln10;
}

void main() {
  const testHashes = <String, String>{
    'standard_4x3': 'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
    'dark_toe_clip': 'L5H2EC=PM+yV0g-mq.wG9c010J}I',
    'bright_pastel': 'LGF5]+Yk^6#M@-5c,1J5@[or[Q6.',
    'solid_1x1': '00Q9',
    'high_freq_4x3': 'LKO2?U%2Tw=w]~RBVZRi};RPxuwH',
  };

  group('optimizedBlurHashDecode accuracy vs reference', () {
    for (final entry in testHashes.entries) {
      if (entry.value.length < 6) continue;
      test('standard (SIMD-Remez) <= 1 LSB for ${entry.key}', () async {
        for (final size in const [
          (1, 1),
          (3, 5),
          (31, 33),
          (32, 32),
          (64, 64),
          (65, 47),
          (128, 96),
        ]) {
          final ref = await blurHashDecode(
            blurHash: entry.value,
            width: size.$1,
            height: size.$2,
          );
          final actual = await optimizedBlurHashDecode(
            blurHash: entry.value,
            width: size.$1,
            height: size.$2,
            optimizationMode: BlurHashOptimizationMode.standard,
          );
          expect(
            _maxChannelError(ref, actual),
            lessThanOrEqualTo(1),
            reason: 'Failed at ${size.$1}x${size.$2} for ${entry.key}',
          );
        }
      });

      test('approximation (Nyquist) <= 3 LSB for ${entry.key}', () async {
        for (final size in const [
          (1, 1),
          (1, 64),
          (64, 1),
          (31, 33),
          (32, 32),
          (64, 64),
          (128, 128),
        ]) {
          final ref = await blurHashDecode(
            blurHash: entry.value,
            width: size.$1,
            height: size.$2,
          );
          final actual = await optimizedBlurHashDecode(
            blurHash: entry.value,
            width: size.$1,
            height: size.$2,
            optimizationMode: BlurHashOptimizationMode.approximation,
          );
          expect(
            _maxChannelError(ref, actual),
            lessThanOrEqualTo(3),
            reason: 'Failed at ${size.$1}x${size.$2} for ${entry.key}',
          );
        }
      });
    }

    test('high punch = 2.5 stays accurate in both modes', () async {
      const hash = 'LEHV6nWB2yk8pyo0adR*.7kCMdnj';
      final ref = await blurHashDecode(
        blurHash: hash,
        width: 64,
        height: 64,
        punch: 2.5,
      );
      final std = await optimizedBlurHashDecode(
        blurHash: hash,
        width: 64,
        height: 64,
        punch: 2.5,
        optimizationMode: BlurHashOptimizationMode.standard,
      );
      final approx = await optimizedBlurHashDecode(
        blurHash: hash,
        width: 64,
        height: 64,
        punch: 2.5,
        optimizationMode: BlurHashOptimizationMode.approximation,
      );
      expect(_maxChannelError(ref, std), lessThanOrEqualTo(1));
      expect(_psnr(ref, approx), greaterThanOrEqualTo(42.0));
    });

    test('alpha channel is always 255', () async {
      final px = await optimizedBlurHashDecode(
        blurHash: 'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
        width: 37,
        height: 29,
        optimizationMode: BlurHashOptimizationMode.standard,
      );
      for (int i = 3; i < px.length; i += 4) {
        expect(px[i], equals(255));
      }
    });

    test('optimizationMode.none matches blurHashDecode byte-for-byte',
        () async {
      const hash = 'LEHV6nWB2yk8pyo0adR*.7kCMdnj';
      final ref = await blurHashDecode(blurHash: hash, width: 32, height: 32);
      final none = await optimizedBlurHashDecode(
        blurHash: hash,
        width: 32,
        height: 32,
        optimizationMode: BlurHashOptimizationMode.none,
      );
      expect(none, equals(ref));
    });
  });

  group('validation & BlurHashImage equality', () {
    test('validateBlurhash rejects invalid strings safely', () {
      expect(validateBlurhash('LEHV6nWB2yk8pyo0adR*.7kCMdnj'), isTrue);
      expect(validateBlurhash(''), isFalse);
      expect(validateBlurhash('short'), isFalse);
      expect(validateBlurhash('LEHV6nWB2yk8'), isFalse);
      expect(validateBlurhash('!EHV6nWB2yk8pyo0adR*.7kCMdnj'), isFalse);
    });

    test('BlurHashImage equality includes dimensions and optimizationMode', () {
      const a = BlurHashImage(
        'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
        decodingWidth: 32,
        decodingHeight: 32,
        optimizationMode: BlurHashOptimizationMode.standard,
      );
      const b = BlurHashImage(
        'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
        decodingWidth: 64,
        decodingHeight: 64,
        optimizationMode: BlurHashOptimizationMode.standard,
      );
      const c = BlurHashImage(
        'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
        decodingWidth: 32,
        decodingHeight: 32,
        optimizationMode: BlurHashOptimizationMode.approximation,
      );
      expect(a, isNot(equals(b)));
      expect(a, isNot(equals(c)));
    });
  });

  group('large pixel-by-pixel regression suite', () {
    test(
        'standard stays 100% <= 1 LSB and approximation >= 44 dB across diverse hashes',
        () async {
      const b83 =
          r'0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~';
      String enc83(int v, int len) {
        final out = List<int>.filled(len, 0);
        for (int i = len - 1; i >= 0; i--) {
          out[i] = b83.codeUnitAt(v % 83);
          v ~/= 83;
        }
        return String.fromCharCodes(out);
      }

      String makeHash(math.Random rng, int nx, int ny, {int? dc}) {
        final sf = (nx - 1) + (ny - 1) * 9;
        final qMax = 5 + rng.nextInt(55);
        final d = dc ??
            ((rng.nextInt(256) << 16) |
                (rng.nextInt(256) << 8) |
                rng.nextInt(256));
        final sb = StringBuffer()
          ..write(enc83(sf, 1))
          ..write(enc83(qMax, 1))
          ..write(enc83(d, 4));
        for (int k = 1; k < nx * ny; k++) {
          final qr = (2 + rng.nextInt(15)).clamp(0, 18);
          final qg = (2 + rng.nextInt(15)).clamp(0, 18);
          final qb = (2 + rng.nextInt(15)).clamp(0, 18);
          sb.write(enc83(qr * 361 + qg * 19 + qb, 2));
        }
        return sb.toString();
      }

      final rng = math.Random(42);
      final realHashes = const [
        'LEHV6nWB2yk8pyo0adR*.7kCMdnj',
        'L5H2EC=PM+yV0g-mq.wG9c010J}I',
        'LGF5]+Yk^6#M@-5c,1J5@[or[Q6.',
        'LKO2?U%2Tw=w]~RBVZRi};RPxuwH',
        'L6PZfSi_.AyE_3t7t7R**0o#DgR4',
        'L9AB*A%M00~q~qRjIUj[00IU9Fof',
        'L45#?h009F_300xu%MRj00Rj?bM{',
        'L8D9u^?b00~qIUWBofof00M{Rjt7',
      ];
      final diverseHashes = <String>[
        ...realHashes,
        for (int i = 0; i < 12; i++) makeHash(rng, 4, 3),
        for (int i = 0; i < 4; i++) makeHash(rng, 6, 4),
        for (int i = 0; i < 2; i++) makeHash(rng, 9, 9),
      ];

      int stdMaxErr = 0;
      int totalChannels = 0;
      for (final h in diverseHashes) {
        for (final sz in const [(32, 32), (64, 64), (37, 53)]) {
          final ref = await blurHashDecode(
            blurHash: h,
            width: sz.$1,
            height: sz.$2,
          );
          final std = await optimizedBlurHashDecode(
            blurHash: h,
            width: sz.$1,
            height: sz.$2,
            optimizationMode: BlurHashOptimizationMode.standard,
          );
          final err = _maxChannelError(ref, std);
          if (err > stdMaxErr) stdMaxErr = err;
          totalChannels += (ref.length ~/ 4) * 3;
        }
      }
      expect(totalChannels, greaterThan(500000));
      expect(stdMaxErr, lessThanOrEqualTo(1));

      // Verify real-world hashes in approximation (Nyquist) stay >= 44 dB PSNR
      for (final h in realHashes) {
        final ref = await blurHashDecode(blurHash: h, width: 128, height: 128);
        final approx = await optimizedBlurHashDecode(
          blurHash: h,
          width: 128,
          height: 128,
          optimizationMode: BlurHashOptimizationMode.approximation,
        );
        expect(_psnr(ref, approx), greaterThanOrEqualTo(44.0));
      }
    });
  });
}
