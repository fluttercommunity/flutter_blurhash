import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// Optimization modes for BlurHash decoder
enum BlurHashOptimizationMode {
  /// Original reference algorithm
  none,

  /// Separable 2D DCT with Float32x4 SIMD and degree-4 Remez sRGB (<= 1 LSB)
  standard,

  /// Nyquist-Adaptive Spectral Lattice with analytic sRGB toe guard and
  /// fixed-point separable upsampling (fastest for larger placeholders)
  approximation,
}

const _digitCharacters =
    "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#\$%*+,-.:;=?@[]^_{|}~";

final Int8List _base83Lookup = _createBase83Lookup();
final Float64List _srgbToLinearTable = _createSrgbToLinearTable();

Int8List _createBase83Lookup() {
  final table = Int8List(128)..fillRange(0, 128, -1);
  for (int i = 0; i < _digitCharacters.length; i++) {
    table[_digitCharacters.codeUnitAt(i)] = i;
  }
  return table;
}

Float64List _createSrgbToLinearTable() {
  final table = Float64List(256);
  for (int i = 0; i < 256; i++) {
    final v = i / 255.0;
    table[i] =
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4).toDouble();
  }
  return table;
}

// Degree-4 Remez minimax polynomial constants for linear -> sRGB (<= 1 LSB error)
final Float32x4 _vZero = Float32x4.splat(0.0);
final Float32x4 _vOne = Float32x4.splat(1.0);
final Float32x4 _vToe = Float32x4.splat(0.0031308);
final Float32x4 _vToeScale = Float32x4.splat(3294.6);
final Float32x4 _vHalf = Float32x4.splat(0.5);
final Float32x4 _vC4 = Float32x4.splat(-66.1936764);
final Float32x4 _vC3 = Float32x4.splat(188.0176312);
final Float32x4 _vC2 = Float32x4.splat(-222.5224560);
final Float32x4 _vC1 = Float32x4.splat(364.7548668);
final Float32x4 _vC0 = Float32x4.splat(-9.1680039);
final Float32x4 _v255 = Float32x4.splat(255.0);

@pragma('vm:prefer-inline')
int _remezLinearToSrgbScalar(double v) {
  if (v <= 0.0) return 0;
  if (v >= 1.0) return 255;
  if (v <= 0.0031308) return (v * 3294.6 + 0.5).toInt();
  final u = sqrt(v);
  var p = -66.1936764;
  p = p * u + 188.0176312;
  p = p * u - 222.5224560;
  p = p * u + 364.7548668;
  p = p * u - 9.1680039;
  final iv = (p + 0.5).toInt();
  return iv < 0 ? 0 : (iv > 255 ? 255 : iv);
}

@pragma('vm:prefer-inline')
Float32x4 _remezLinearToSrgbSimd(Float32x4 v) {
  final vc = v.clamp(_vZero, _vOne);
  final u = vc.sqrt();
  var p = _vC4 * u + _vC3;
  p = p * u + _vC2;
  p = p * u + _vC1;
  p = p * u + _vC0;
  final lin = vc * _vToeScale;
  final mask = vc.lessThanOrEqual(_vToe);
  final sel = mask.select(lin, p);
  return (sel + _vHalf).clamp(_vZero, _v255);
}

class _ParsedBlurHash {
  const _ParsedBlurHash({
    required this.numX,
    required this.numY,
    required this.colR,
    required this.colG,
    required this.colB,
    required this.clipsToe,
  });

  final int numX;
  final int numY;
  final Float32List colR;
  final Float32List colG;
  final Float32List colB;
  final bool clipsToe;
}

_ParsedBlurHash _parseBlurHash(String blurHash, double punch) {
  _validateBlurHash(blurHash);

  final sizeFlag = _decode83Range(blurHash, 0, 1);
  final numY = (sizeFlag ~/ 9) + 1;
  final numX = (sizeFlag % 9) + 1;

  final quantisedMaximumValue = _decode83Range(blurHash, 1, 2);
  final adjustedPunch = ((quantisedMaximumValue + 1) / 166.0) * punch;

  final total = numX * numY;
  final colR = Float32List(total);
  final colG = Float32List(total);
  final colB = Float32List(total);

  final dcValue = _decode83Range(blurHash, 2, 6);
  colR[0] = _srgbToLinearTable[(dcValue >> 16) & 255];
  colG[0] = _srgbToLinearTable[(dcValue >> 8) & 255];
  colB[0] = _srgbToLinearTable[dcValue & 255];

  double acAbsR = 0.0;
  double acAbsG = 0.0;
  double acAbsB = 0.0;
  for (int i = 1; i < total; i++) {
    final value = _decode83Range(blurHash, 4 + i * 2, 6 + i * 2);
    final qr = (value ~/ 361) - 9;
    final qg = ((value ~/ 19) % 19) - 9;
    final qb = (value % 19) - 9;

    final r = (qr / 9.0) * (qr.abs() / 9.0) * adjustedPunch;
    final g = (qg / 9.0) * (qg.abs() / 9.0) * adjustedPunch;
    final b = (qb / 9.0) * (qb.abs() / 9.0) * adjustedPunch;

    colR[i] = r;
    colG[i] = g;
    colB[i] = b;

    acAbsR += r.abs();
    acAbsG += g.abs();
    acAbsB += b.abs();
  }

  // Analytic lower bound: detect if any channel can cross the sRGB dark toe (0.0031308)
  final clipsToe = (colR[0] - acAbsR <= 0.0031308) ||
      (colG[0] - acAbsG <= 0.0031308) ||
      (colB[0] - acAbsB <= 0.0031308);

  return _ParsedBlurHash(
    numX: numX,
    numY: numY,
    colR: colR,
    colG: colG,
    colB: colB,
    clipsToe: clipsToe,
  );
}

Uint8List _decodeSimdRemez(_ParsedBlurHash parsed, int width, int height) {
  final numX = parsed.numX;
  final numY = parsed.numY;
  final colR = parsed.colR;
  final colG = parsed.colG;
  final colB = parsed.colB;

  final blocks = width >> 2;
  final remStart = blocks << 2;
  final rem = width - remStart;

  // Pack X cosine basis in 4-pixel Float32x4 blocks for SIMD execution
  final cosX4 = Float32x4List(blocks * numX);
  for (int b = 0; b < blocks; b++) {
    final x0 = b << 2;
    final base = b * numX;
    cosX4[base] = _vOne;
    for (int i = 1; i < numX; i++) {
      final f = pi * i / width;
      cosX4[base + i] = Float32x4(
        cos(f * x0),
        cos(f * (x0 + 1)),
        cos(f * (x0 + 2)),
        cos(f * (x0 + 3)),
      );
    }
  }

  final cosXTail = rem > 0 ? Float32List(rem * numX) : null;
  if (cosXTail != null) {
    for (int rx = 0; rx < rem; rx++) {
      final x = remStart + rx;
      final base = rx * numX;
      cosXTail[base] = 1.0;
      for (int i = 1; i < numX; i++) {
        cosXTail[base + i] = cos((pi * x * i) / width);
      }
    }
  }

  final cosY = Float32List(height * numY);
  for (int y = 0; y < height; y++) {
    final base = y * numY;
    cosY[base] = 1.0;
    for (int j = 1; j < numY; j++) {
      cosY[base + j] = cos((pi * y * j) / height);
    }
  }

  final rowR = Float32List(numX);
  final rowG = Float32List(numX);
  final rowB = Float32List(numX);
  final rowR4 = List<Float32x4>.filled(numX, _vZero);
  final rowG4 = List<Float32x4>.filled(numX, _vZero);
  final rowB4 = List<Float32x4>.filled(numX, _vZero);

  final pixels = Uint8List(width * height * 4);
  int p = 0;

  for (int y = 0; y < height; y++) {
    final yBase = y * numY;

    // Separable Y reduction: collapse numY rows into numX per-row coefficients
    for (int i = 0; i < numX; i++) {
      double rr = colR[i];
      double rg = colG[i];
      double rb = colB[i];
      for (int j = 1; j < numY; j++) {
        final cy = cosY[yBase + j];
        final off = j * numX + i;
        rr += colR[off] * cy;
        rg += colG[off] * cy;
        rb += colB[off] * cy;
      }
      rowR[i] = rr;
      rowG[i] = rg;
      rowB[i] = rb;
      rowR4[i] = Float32x4.splat(rr);
      rowG4[i] = Float32x4.splat(rg);
      rowB4[i] = Float32x4.splat(rb);
    }

    // 4-pixel SIMD X pass
    for (int b = 0; b < blocks; b++) {
      final base = b * numX;
      var vr = rowR4[0];
      var vg = rowG4[0];
      var vb = rowB4[0];
      for (int i = 1; i < numX; i++) {
        final cx = cosX4[base + i];
        vr += rowR4[i] * cx;
        vg += rowG4[i] * cx;
        vb += rowB4[i] * cx;
      }
      final sr = _remezLinearToSrgbSimd(vr);
      final sg = _remezLinearToSrgbSimd(vg);
      final sb = _remezLinearToSrgbSimd(vb);

      pixels[p++] = sr.x.toInt();
      pixels[p++] = sg.x.toInt();
      pixels[p++] = sb.x.toInt();
      pixels[p++] = 255;

      pixels[p++] = sr.y.toInt();
      pixels[p++] = sg.y.toInt();
      pixels[p++] = sb.y.toInt();
      pixels[p++] = 255;

      pixels[p++] = sr.z.toInt();
      pixels[p++] = sg.z.toInt();
      pixels[p++] = sb.z.toInt();
      pixels[p++] = 255;

      pixels[p++] = sr.w.toInt();
      pixels[p++] = sg.w.toInt();
      pixels[p++] = sb.w.toInt();
      pixels[p++] = 255;
    }

    // Scalar tail for width % 4 != 0
    if (cosXTail != null) {
      for (int rx = 0; rx < rem; rx++) {
        final base = rx * numX;
        double r = rowR[0];
        double g = rowG[0];
        double b = rowB[0];
        for (int i = 1; i < numX; i++) {
          final cx = cosXTail[base + i];
          r += rowR[i] * cx;
          g += rowG[i] * cx;
          b += rowB[i] * cx;
        }
        pixels[p++] = _remezLinearToSrgbScalar(r);
        pixels[p++] = _remezLinearToSrgbScalar(g);
        pixels[p++] = _remezLinearToSrgbScalar(b);
        pixels[p++] = 255;
      }
    }
  }

  return pixels;
}

Uint8List _decodeNyquist(_ParsedBlurHash parsed, int width, int height) {
  final numX = parsed.numX;
  final numY = parsed.numY;
  final colR = parsed.colR;
  final colG = parsed.colG;
  final colB = parsed.colB;

  final mult = parsed.clipsToe ? 8 : 5;
  final cw = min(width, max(16, numX * mult));
  final ch = min(height, max(16, numY * mult));

  // Fall back to full-resolution SIMD-Remez when target is small or 1px-thin
  if (width < 2 || height < 2 || (width <= cw && height <= ch)) {
    return _decodeSimdRemez(parsed, width, height);
  }

  final stepX = (width - 1) / (cw - 1);
  final stepY = (height - 1) / (ch - 1);

  final cosX = Float32List(cw * numX);
  for (int cx = 0; cx < cw; cx++) {
    final px = cx * stepX;
    final base = cx * numX;
    cosX[base] = 1.0;
    for (int i = 1; i < numX; i++) {
      cosX[base + i] = cos((pi * px * i) / width);
    }
  }

  final rowR = Float32List(numX);
  final rowG = Float32List(numX);
  final rowB = Float32List(numX);
  final coarse = Uint8List(cw * ch * 3);
  int cp = 0;

  for (int cy = 0; cy < ch; cy++) {
    final py = cy * stepY;
    for (int i = 0; i < numX; i++) {
      rowR[i] = colR[i];
      rowG[i] = colG[i];
      rowB[i] = colB[i];
    }
    for (int j = 1; j < numY; j++) {
      final by = cos((pi * py * j) / height);
      final jOff = j * numX;
      for (int i = 0; i < numX; i++) {
        rowR[i] += colR[jOff + i] * by;
        rowG[i] += colG[jOff + i] * by;
        rowB[i] += colB[jOff + i] * by;
      }
    }
    for (int cx = 0; cx < cw; cx++) {
      final base = cx * numX;
      double r = rowR[0];
      double g = rowG[0];
      double b = rowB[0];
      for (int i = 1; i < numX; i++) {
        final bx = cosX[base + i];
        r += rowR[i] * bx;
        g += rowG[i] * bx;
        b += rowB[i] * bx;
      }
      coarse[cp++] = _remezLinearToSrgbScalar(r);
      coarse[cp++] = _remezLinearToSrgbScalar(g);
      coarse[cp++] = _remezLinearToSrgbScalar(b);
    }
  }

  // Precompute horizontal fixed-point Q8 blend weights
  final hIdx = Int32List(width);
  final hW1 = Int32List(width);
  final denX = width - 1;
  for (int x = 0; x < width; x++) {
    final num = x * (cw - 1);
    int i0 = num ~/ denX;
    int rem = num - i0 * denX;
    if (i0 >= cw - 1) {
      i0 = cw - 2;
      rem = denX;
    }
    hIdx[x] = i0 * 3;
    hW1[x] = ((rem << 8) + (denX >> 1)) ~/ denX;
  }

  // Separable horizontal upsample: cw -> width
  final hBuf = Uint8List(ch * width * 3);
  int hp = 0;
  for (int cy = 0; cy < ch; cy++) {
    final cRow = cy * cw * 3;
    for (int x = 0; x < width; x++) {
      final s0 = cRow + hIdx[x];
      final w1 = hW1[x];
      final w0 = 256 - w1;
      hBuf[hp++] = (coarse[s0] * w0 + coarse[s0 + 3] * w1 + 128) >> 8;
      hBuf[hp++] = (coarse[s0 + 1] * w0 + coarse[s0 + 4] * w1 + 128) >> 8;
      hBuf[hp++] = (coarse[s0 + 2] * w0 + coarse[s0 + 5] * w1 + 128) >> 8;
    }
  }

  // Separable vertical upsample: ch -> height (directly into RGBA8)
  final pixels = Uint8List(width * height * 4);
  final denY = height - 1;
  final rowStride = width * 3;
  int op = 0;
  for (int y = 0; y < height; y++) {
    final num = y * (ch - 1);
    int i0 = num ~/ denY;
    int rem = num - i0 * denY;
    if (i0 >= ch - 1) {
      i0 = ch - 2;
      rem = denY;
    }
    final w1 = ((rem << 8) + (denY >> 1)) ~/ denY;
    final w0 = 256 - w1;
    int r0 = i0 * rowStride;
    int r1 = r0 + rowStride;
    for (int x = 0; x < width; x++) {
      pixels[op++] = (hBuf[r0++] * w0 + hBuf[r1++] * w1 + 128) >> 8;
      pixels[op++] = (hBuf[r0++] * w0 + hBuf[r1++] * w1 + 128) >> 8;
      pixels[op++] = (hBuf[r0++] * w0 + hBuf[r1++] * w1 + 128) >> 8;
      pixels[op++] = 255;
    }
  }

  return pixels;
}

/// Optimized BlurHash decode implementation
Future<Uint8List> optimizedBlurHashDecode({
  required String blurHash,
  required int width,
  required int height,
  double punch = 1.0,
  BlurHashOptimizationMode optimizationMode = BlurHashOptimizationMode.standard,
}) {
  if (optimizationMode == BlurHashOptimizationMode.none) {
    return blurHashDecode(
      blurHash: blurHash,
      width: width,
      height: height,
      punch: punch,
    );
  }

  final parsed = _parseBlurHash(blurHash, punch);
  final pixels = optimizationMode == BlurHashOptimizationMode.approximation
      ? _decodeNyquist(parsed, width, height)
      : _decodeSimdRemez(parsed, width, height);

  return Future.value(pixels);
}

Future<Uint8List> blurHashDecode({
  required String blurHash,
  required int width,
  required int height,
  double punch = 1.0,
}) {
  _validateBlurHash(blurHash);

  final sizeFlag = _decode83Range(blurHash, 0, 1);
  final numY = (sizeFlag ~/ 9) + 1;
  final numX = (sizeFlag % 9) + 1;

  final quantisedMaximumValue = _decode83Range(blurHash, 1, 2);
  final maximumValue = (quantisedMaximumValue + 1) / 166;

  final colors = List<List<double>>.filled(numX * numY, const [0, 0, 0]);

  for (var i = 0; i < colors.length; i++) {
    if (i == 0) {
      final value = _decode83Range(blurHash, 2, 6);
      colors[i] = _decodeDC(value);
    } else {
      final value = _decode83Range(blurHash, 4 + i * 2, 6 + i * 2);
      colors[i] = _decodeAC(value, maximumValue * punch);
    }
  }

  final bytesPerRow = width * 4;
  final pixels = Uint8List(bytesPerRow * height);

  int p = 0;
  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      var r = .0;
      var g = .0;
      var b = .0;

      for (int j = 0; j < numY; j++) {
        for (int i = 0; i < numX; i++) {
          final basis = cos((pi * x * i) / width) * cos((pi * y * j) / height);
          var color = colors[i + j * numX];
          r += color[0] * basis;
          g += color[1] * basis;
          b += color[2] * basis;
        }
      }

      pixels[p++] = _linearTosRGB(r);
      pixels[p++] = _linearTosRGB(g);
      pixels[p++] = _linearTosRGB(b);
      pixels[p++] = 255;
    }
  }

  return Future.value(pixels);
}

Future<ui.Image> blurHashDecodeImage({
  required String blurHash,
  required int width,
  required int height,
  double punch = 1.0,
  BlurHashOptimizationMode optimizationMode = BlurHashOptimizationMode.standard,
}) async {
  _validateBlurHash(blurHash);

  final completer = Completer<ui.Image>();

  final Uint8List pixels;
  if (optimizationMode != BlurHashOptimizationMode.none) {
    pixels = await optimizedBlurHashDecode(
      blurHash: blurHash,
      width: width,
      height: height,
      punch: punch,
      optimizationMode: optimizationMode,
    );
  } else {
    pixels = await blurHashDecode(
      blurHash: blurHash,
      width: width,
      height: height,
      punch: punch,
    );
  }

  if (kIsWeb) {
    completer.complete(_createBmp(pixels, width, height));
  } else {
    ui.decodeImageFromPixels(
        pixels, width, height, ui.PixelFormat.rgba8888, completer.complete);
  }

  return completer.future;
}

Future<ui.Image> _createBmp(Uint8List pixels, int width, int height) async {
  int size = (width * height * 4) + 122;
  final bmp = Uint8List(size);
  final ByteData header = bmp.buffer.asByteData();
  header.setUint8(0x0, 0x42);
  header.setUint8(0x1, 0x4d);
  header.setInt32(0x2, size, Endian.little);
  header.setInt32(0xa, 122, Endian.little);
  header.setUint32(0xe, 108, Endian.little);
  header.setUint32(0x12, width, Endian.little);
  header.setUint32(0x16, -height, Endian.little);
  header.setUint16(0x1a, 1, Endian.little);
  header.setUint32(0x1c, 32, Endian.little);
  header.setUint32(0x1e, 3, Endian.little);
  header.setUint32(0x22, width * height * 4, Endian.little);
  header.setUint32(0x36, 0x000000ff, Endian.little);
  header.setUint32(0x3a, 0x0000ff00, Endian.little);
  header.setUint32(0x3e, 0x00ff0000, Endian.little);
  header.setUint32(0x42, 0xff000000, Endian.little);
  bmp.setRange(122, size, pixels);
  final codec = await ui.instantiateImageCodec(bmp);
  final frame = await codec.getNextFrame();
  return frame.image;
}

double _sRGBToLinear(int value) => _srgbToLinearTable[value & 255];

int _linearTosRGB(double value) {
  final v = max(0, min(1, value));
  if (v <= 0.0031308) {
    return (v * 12.92 * 255 + 0.5).round();
  } else {
    return ((1.055 * pow(v, 1 / 2.4) - 0.055) * 255 + 0.5).round();
  }
}

void _validateBlurHash(String blurHash) {
  if (blurHash.length < 6) {
    throw Exception('The blurhash string must be at least 6 characters');
  }

  final sizeFlag = _decode83Range(blurHash, 0, 1);
  final numY = (sizeFlag ~/ 9) + 1;
  final numX = (sizeFlag % 9) + 1;

  if (blurHash.length != 4 + 2 * numX * numY) {
    throw Exception(
        'blurhash length mismatch: length is ${blurHash.length} but '
        'it should be ${4 + 2 * numX * numY}');
  }
}

int _sign(double n) => (n < 0 ? -1 : 1);

num _signPow(double val, double exp) => _sign(val) * pow(val.abs(), exp);

@pragma('vm:prefer-inline')
int _decode83Range(String str, int start, int end) {
  var value = 0;
  for (var i = start; i < end; i++) {
    final code = str.codeUnitAt(i);
    if (code >= 128) {
      throw ArgumentError.value(str, 'str');
    }
    final digit = _base83Lookup[code];
    if (digit < 0) {
      throw ArgumentError.value(str, 'str');
    }
    value = value * 83 + digit;
  }
  return value;
}

List<double> _decodeDC(int value) {
  final intR = value >> 16;
  final intG = (value >> 8) & 255;
  final intB = value & 255;
  return [_sRGBToLinear(intR), _sRGBToLinear(intG), _sRGBToLinear(intB)];
}

List<double> _decodeAC(int value, double maximumValue) {
  final quantR = (value / (19 * 19)).floor();
  final quantG = (value / 19).floor() % 19;
  final quantB = value % 19;

  final rgb = [
    _signPow((quantR - 9) / 9, 2.0) * maximumValue,
    _signPow((quantG - 9) / 9, 2.0) * maximumValue,
    _signPow((quantB - 9) / 9, 2.0) * maximumValue,
  ];

  return rgb;
}

bool validateBlurhash(String blurhash) {
  if (blurhash.isEmpty || blurhash.length < 6) {
    debugPrint('Blurhash should be at least 6 characters');
    return false;
  }

  final int sizeFlag;
  try {
    sizeFlag = _decode83Range(blurhash, 0, 1);
  } on ArgumentError {
    debugPrint('Blurhash contains invalid base83 character');
    return false;
  }

  final y = (sizeFlag ~/ 9) + 1;
  final x = (sizeFlag % 9) + 1;

  if (blurhash.length != 4 + 2 * x * y) {
    debugPrint(
        "blurhash length mismatch: length is ${blurhash.length} but it should be ${4 + 2 * x * y}");
    return false;
  }

  return true;
}
