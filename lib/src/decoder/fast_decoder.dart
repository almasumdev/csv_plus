import '../core/csv_config.dart';
import '../core/date_order.dart';
import '../core/csv_exception.dart';

// ASCII constants for hot-loop byte comparison
const _lf = 10; // \n
const _cr = 13; // \r
const _dot = 46; // .
const _minus = 45; // -
const _zero = 48; // 0
const _nine = 57; // 9
const _lowerE = 101; // e
const _upperE = 69; // E
const _lowerF = 102; // f
const _lowerT = 116; // t
const _plus = 43; // +
const _space = 32; //
const _upperT = 84; // T
const _colon = 58; // :
const _slash = 47; // /
const _bom = 0xFEFF;

// 'true' / 'false' byte sequences
const _lowerR = 114;
const _lowerU = 117;
const _lowerA = 97;
const _lowerL = 108;
const _lowerS = 115;

/// High-performance batch CSV decoder using byte-level (`codeUnits`) parsing.
///
/// Techniques:
/// - Direct codeUnit array indexing (no string ops in hot loop)
/// - Labeled loop control flow (`outerLoop`, `cell_loop`)
/// - Type inference by first-byte detection
/// - substring + replaceRange for quoted fields (avoids StringBuffer)
/// - Row pre-sizing after first row for fewer allocations
///
/// ## Parsing semantics
///
/// All csv_plus decoders (this batch decoder, [decodeStrings], and the
/// streaming `CsvDecoder`) implement one shared semantics:
///
/// - An empty line reads as a row with one empty field, per RFC 4180.
///   With [CsvConfig.skipEmptyLines] (the default), rows consisting of a
///   single empty field are dropped; rows of several empty fields (`,,`)
///   are always kept.
/// - Text after a closing quote is appended to the field, so `"a"x` reads
///   `ax` (Excel behavior). With [CsvConfig.strict] it throws instead.
/// - An unterminated quote consumes the rest of the input as field content
///   (throws under [CsvConfig.strict]).
/// - With [CsvConfig.hasHeader], the first surviving row is the header row.
///   Header cells are read as raw strings: no type inference, no
///   [CsvConfig.decoderTransform].
/// - Quoted fields are never type-inferred; quoting opts a value out of
///   [CsvConfig.dynamicTyping].
class FastDecoder {
  /// Create a batch decoder instance (stateless, reusable).
  const FastDecoder();

  /// Decode CSV string with automatic type inference.
  ///
  /// When [CsvConfig.hasHeader] is set, the header row is consumed (its
  /// names feed [CsvConfig.decoderTransform]) and only data rows are
  /// returned. Use [decodeWithHeaders] to also get the header names.
  List<List<dynamic>> decode(String input, CsvConfig config) {
    return _decodeTyped(input, config, null);
  }

  /// Decode CSV string, returning the header row and typed data rows in a
  /// single pass.
  ///
  /// The first surviving row is always treated as the header row (as if
  /// [CsvConfig.hasHeader] were set) and is returned as raw strings.
  ({List<String> headers, List<List<dynamic>> rows}) decodeWithHeaders(
    String input,
    CsvConfig config,
  ) {
    final headers = <String>[];
    final rows = _decodeTyped(
      input,
      config.hasHeader ? config : config.copyWith(hasHeader: true),
      headers,
    );
    return (headers: headers, rows: rows);
  }

  List<List<dynamic>> _decodeTyped(
    String input,
    CsvConfig config,
    List<String>? headerSink,
  ) {
    if (input.isEmpty) return [];

    final bytes = input.codeUnits;
    final len = bytes.length;
    final delimBytes = config.fieldDelimiter.codeUnits;
    final delimLen = delimBytes.length;
    final firstDelim = delimBytes[0];
    final singleCharDelim = delimLen == 1;
    final quoteCode = config.quoteCharacter.codeUnitAt(0);
    final escapeCode = config.escapeCharacter.codeUnitAt(0);
    final skipEmpty = config.skipEmptyLines;
    final skipSpace = config.skipInitialSpace;
    final nullValues = config.nullValues;
    final hasNullValues = nullValues.isNotEmpty;
    final boolValues = config.boolValues;
    final hasBoolValues = boolValues.isNotEmpty;
    // nullValues and boolValues apply only to a value that reads as text, so
    // the numeric and boolean fast paths above never reach them. That is what
    // keeps this in step with the streaming decoder.
    dynamic nullify(dynamic v, bool rowTyping) {
      // The header row is never typed, so a header that happens to match stays
      // the text it was and remains usable as a key.
      if (!rowTyping || v is! String) return v;
      if (hasNullValues && nullValues.contains(v)) return null;
      if (hasBoolValues) return boolValues[v] ?? v;
      return v;
    }

    final dynamicTyping = config.dynamicTyping;
    final parseDates = config.parseDates;
    final dateOrder = config.dateOrder;
    final monthNames = config.monthNames;
    final trimFields = config.trimFields;
    final transform = config.decoderTransform;
    final hasHeader = config.hasHeader;
    final strict = config.strict;
    final hasComment = config.comment != null && config.comment!.isNotEmpty;
    final commentCode = hasComment ? config.comment!.codeUnitAt(0) : -1;
    final skipRows = config.skipRows;
    final maxRows = config.maxRows;

    final rows = <List<dynamic>>[];
    List<String>? headers;
    var headerDone = false;
    var cursor = 0;
    var colCount = -1;
    var rowIndex = 0;
    var skipped = 0;
    var dataCount = 0;

    // Strip BOM
    if (len > 0 && bytes[0] == _bom) cursor = 1;

    outerLoop:
    while (cursor < len) {
      // Comment line: drop the whole physical line before parsing it.
      if (hasComment && bytes[cursor] == commentCode) {
        cursor++;
        while (cursor < len && bytes[cursor] != _lf && bytes[cursor] != _cr) {
          cursor++;
        }
        if (cursor < len) {
          final term = bytes[cursor];
          cursor++;
          if (term == _cr && cursor < len && bytes[cursor] == _lf) cursor++;
        }
        rowIndex++;
        continue outerLoop;
      }

      // Fast path: zero-length line skipped under skipEmptyLines. When not
      // skipping, fall through so the cell loop reads it as one empty field.
      final rowCh = bytes[cursor];
      if (rowCh <= _cr && (rowCh == _cr || rowCh == _lf)) {
        if (skipEmpty) {
          cursor++;
          if (rowCh == _cr && cursor < len && bytes[cursor] == _lf) cursor++;
          rowIndex++;
          continue outerLoop;
        }
      }

      final isHeaderRow = hasHeader && !headerDone;
      final rowTyping = dynamicTyping && !isHeaderRow;
      final rowTransform = isHeaderRow ? null : transform;
      final hasTransform = rowTransform != null;

      final currentRow = colCount > 0
          ? List<dynamic>.generate(colCount, (_) => null, growable: true)
          : <dynamic>[];
      var cellIdx = 0;

      // Read cells in this row
      while (true) {
        if (cursor >= len) {
          _addCell(currentRow, cellIdx, colCount, rowTyping ? null : '');
          cellIdx++;
          break;
        }

        if (skipSpace) {
          while (cursor < len && bytes[cursor] == _space) {
            cursor++;
          }
          if (cursor >= len) continue;
        }
        final ch = bytes[cursor];

        if (ch <= _cr && (ch == _cr || ch == _lf)) {
          _addCell(currentRow, cellIdx, colCount, rowTyping ? null : '');
          cellIdx++;
          cursor++;
          if (ch == _cr && cursor < len && bytes[cursor] == _lf) cursor++;
          break;
        }

        if (ch == quoteCode) {
          // --- Quoted string: substring approach ---
          cursor++;
          final start = cursor;
          List<int>? escapePositions;
          var closed = false;
          while (cursor < len) {
            final c = bytes[cursor];
            if (c == escapeCode &&
                cursor + 1 < len &&
                bytes[cursor + 1] == quoteCode) {
              (escapePositions ??= []).add(cursor - start);
              cursor += 2;
            } else if (c == quoteCode) {
              cursor++;
              closed = true;
              break;
            } else {
              cursor++;
            }
          }
          if (!closed && strict) {
            throw CsvParseException(
              'Unterminated quoted field',
              row: rowIndex,
              column: cellIdx,
              offset: start - 1,
            );
          }
          String value = input.substring(start, closed ? cursor - 1 : cursor);
          if (escapePositions != null) {
            for (var i = escapePositions.length - 1; i >= 0; i--) {
              value = value.replaceRange(
                escapePositions[i],
                escapePositions[i] + 1,
                '',
              );
            }
          }
          // Text after the closing quote up to the next boundary is
          // appended to the field (Excel behavior); strict mode throws.
          if (closed && cursor < len) {
            final after = bytes[cursor];
            final atBoundary =
                (after <= _cr && (after == _cr || after == _lf)) ||
                (singleCharDelim
                    ? after == firstDelim
                    : _matchDelim(bytes, cursor, delimBytes, delimLen, len));
            if (!atBoundary) {
              if (strict) {
                throw CsvParseException(
                  'Unexpected character after closing quote',
                  row: rowIndex,
                  column: cellIdx,
                  offset: cursor,
                );
              }
              final junkStart = cursor;
              while (cursor < len) {
                final c = bytes[cursor];
                if (c == firstDelim) {
                  if (singleCharDelim ||
                      _matchDelim(bytes, cursor, delimBytes, delimLen, len)) {
                    break;
                  }
                } else if (c <= _cr && (c == _lf || c == _cr)) {
                  break;
                }
                cursor++;
              }
              value = value + input.substring(junkStart, cursor);
            }
          }
          dynamic cell = value;
          if (hasTransform) {
            final hdr = (headers != null && cellIdx < headers.length)
                ? headers[cellIdx]
                : null;
            cell = rowTransform(cell, cellIdx, hdr);
          }
          _addCell(currentRow, cellIdx, colCount, cell);
          cellIdx++;
        } else if (singleCharDelim
            ? ch == firstDelim
            : _matchDelim(bytes, cursor, delimBytes, delimLen, len)) {
          // --- Empty field (consecutive delimiter) ---
          dynamic cell = rowTyping ? null : '';
          if (hasTransform) {
            final hdr = (headers != null && cellIdx < headers.length)
                ? headers[cellIdx]
                : null;
            cell = rowTransform(cell, cellIdx, hdr);
          }
          _addCell(currentRow, cellIdx, colCount, cell);
          cellIdx++;
        } else if (rowTyping && (ch == _lowerT || ch == _lowerF)) {
          // --- Try boolean by individual byte check ---
          var matched = false;
          if (ch == _lowerT) {
            if (cursor + 4 <= len &&
                bytes[cursor + 1] == _lowerR &&
                bytes[cursor + 2] == _lowerU &&
                bytes[cursor + 3] == _lowerE) {
              final after = cursor + 4;
              if (after >= len ||
                  bytes[after] == _cr ||
                  bytes[after] == _lf ||
                  (singleCharDelim
                      ? bytes[after] == firstDelim
                      : _matchDelim(bytes, after, delimBytes, delimLen, len))) {
                dynamic cell = true;
                cursor += 4;
                if (hasTransform) {
                  final hdr = (headers != null && cellIdx < headers.length)
                      ? headers[cellIdx]
                      : null;
                  cell = rowTransform(cell, cellIdx, hdr);
                }
                _addCell(currentRow, cellIdx, colCount, cell);
                cellIdx++;
                matched = true;
              }
            }
          } else {
            if (cursor + 5 <= len &&
                bytes[cursor + 1] == _lowerA &&
                bytes[cursor + 2] == _lowerL &&
                bytes[cursor + 3] == _lowerS &&
                bytes[cursor + 4] == _lowerE) {
              final after = cursor + 5;
              if (after >= len ||
                  bytes[after] == _cr ||
                  bytes[after] == _lf ||
                  (singleCharDelim
                      ? bytes[after] == firstDelim
                      : _matchDelim(bytes, after, delimBytes, delimLen, len))) {
                dynamic cell = false;
                cursor += 5;
                if (hasTransform) {
                  final hdr = (headers != null && cellIdx < headers.length)
                      ? headers[cellIdx]
                      : null;
                  cell = rowTransform(cell, cellIdx, hdr);
                }
                _addCell(currentRow, cellIdx, colCount, cell);
                cellIdx++;
                matched = true;
              }
            }
          }
          if (!matched) {
            // Fall through to unquoted string
            final start = cursor;
            cursor++;
            while (cursor < len) {
              final c = bytes[cursor];
              if (c == firstDelim) {
                if (singleCharDelim ||
                    _matchDelim(bytes, cursor, delimBytes, delimLen, len)) {
                  break;
                }
              } else if (c <= _cr && (c == _lf || c == _cr)) {
                break;
              }
              cursor++;
            }
            var raw = input.substring(start, cursor);
            if (trimFields) raw = raw.trim();
            dynamic cell = trimFields && rowTyping
                ? inferType(
                    raw,
                    parseDates: parseDates,
                    dateOrder: dateOrder,
                    monthNames: monthNames,
                    nullValues: nullValues,
                    boolValues: boolValues,
                  )
                : nullify(raw, rowTyping);
            // Dates may start with a letter (April 3 2024), so this branch
            // needs the same step as the numeric one to match streaming.
            if (rowTyping && parseDates && cell is String) {
              cell =
                  tryParseDate(cell, dateOrder, monthNames: monthNames) ?? cell;
            }
            if (hasTransform) {
              final hdr = (headers != null && cellIdx < headers.length)
                  ? headers[cellIdx]
                  : null;
              cell = rowTransform(cell, cellIdx, hdr);
            }
            _addCell(currentRow, cellIdx, colCount, cell);
            cellIdx++;
          }
        } else if (rowTyping &&
            (ch == _minus || (ch >= _zero && ch <= _nine))) {
          // --- Number (int or double) ---
          final start = cursor;
          // Data-loss guard: a multi-digit run starting with 0 stays text
          // (007 is an identifier, not the number 7).
          final digitIdx = ch == _minus ? cursor + 1 : cursor;
          final zeroLed =
              digitIdx + 1 < len &&
              bytes[digitIdx] == _zero &&
              bytes[digitIdx + 1] >= _zero &&
              bytes[digitIdx + 1] <= _nine;
          var isDouble = false;
          cursor++;
          while (cursor < len) {
            final c = bytes[cursor];
            if (c >= _zero && c <= _nine) {
              cursor++;
            } else if (c == _dot || c == _lowerE || c == _upperE) {
              isDouble = true;
              cursor++;
            } else if (c == _plus || c == _minus) {
              cursor++;
            } else {
              break;
            }
          }

          // Verify the field ends at a boundary (delimiter/CR/LF/EOF)
          final atBoundary =
              cursor >= len ||
              (bytes[cursor] <= _cr &&
                  (bytes[cursor] == _cr || bytes[cursor] == _lf)) ||
              (singleCharDelim
                  ? bytes[cursor] == firstDelim
                  : _matchDelim(bytes, cursor, delimBytes, delimLen, len));

          dynamic cell;
          if (atBoundary && !zeroLed) {
            final numStr = trimFields
                ? input.substring(start, cursor).trim()
                : input.substring(start, cursor);
            if (isDouble) {
              // Non-finite results (1e999) would corrupt the value.
              final d = double.tryParse(numStr);
              cell = (d != null && d.isFinite) ? d : numStr;
            } else if (cursor - start - (ch == _minus ? 1 : 0) > 15) {
              // Data-loss guard: past 15 digits, web (and Excel) precision
              // is not exact, so long digit runs stay text everywhere.
              // Mid-string signs can overcount the length, but those
              // strings fail int.tryParse and stay text regardless.
              cell = numStr;
            } else {
              cell = int.tryParse(numStr) ?? numStr;
            }
          } else {
            // Not a clean number: rescan to the boundary as a string
            while (cursor < len) {
              final c = bytes[cursor];
              if (c == firstDelim) {
                if (singleCharDelim ||
                    _matchDelim(bytes, cursor, delimBytes, delimLen, len)) {
                  break;
                }
              } else if (c <= _cr && (c == _lf || c == _cr)) {
                break;
              }
              cursor++;
            }
            final raw = input.substring(start, cursor);
            cell = trimFields
                ? inferType(
                    raw.trim(),
                    parseDates: parseDates,
                    dateOrder: dateOrder,
                    monthNames: monthNames,
                    nullValues: nullValues,
                    boolValues: boolValues,
                  )
                : raw;
          }
          cell = nullify(cell, rowTyping);
          if (parseDates && cell is String) {
            cell =
                tryParseDate(cell, dateOrder, monthNames: monthNames) ?? cell;
          }
          if (hasTransform) {
            final hdr = (headers != null && cellIdx < headers.length)
                ? headers[cellIdx]
                : null;
            cell = rowTransform(cell, cellIdx, hdr);
          }
          _addCell(currentRow, cellIdx, colCount, cell);
          cellIdx++;
        } else {
          // --- Unquoted string ---
          final start = cursor;
          cursor++;
          while (cursor < len) {
            final c = bytes[cursor];
            if (c == firstDelim) {
              if (singleCharDelim ||
                  _matchDelim(bytes, cursor, delimBytes, delimLen, len)) {
                break;
              }
            } else if (c <= _cr && (c == _lf || c == _cr)) {
              break;
            }
            cursor++;
          }
          var rawText = input.substring(start, cursor);
          if (trimFields) rawText = rawText.trim();
          dynamic cell = trimFields && rowTyping
              ? inferType(
                  rawText,
                  parseDates: parseDates,
                  dateOrder: dateOrder,
                  monthNames: monthNames,
                  nullValues: nullValues,
                  boolValues: boolValues,
                )
              : nullify(rawText, rowTyping);
          if (rowTyping && parseDates && cell is String) {
            cell =
                tryParseDate(cell, dateOrder, monthNames: monthNames) ?? cell;
          }
          if (hasTransform) {
            final hdr = (headers != null && cellIdx < headers.length)
                ? headers[cellIdx]
                : null;
            cell = rowTransform(cell, cellIdx, hdr);
          }
          _addCell(currentRow, cellIdx, colCount, cell);
          cellIdx++;
        }

        // --- After cell: consume separator or end row ---
        if (cursor >= len) break;
        final next = bytes[cursor];
        if (next <= _cr && (next == _cr || next == _lf)) {
          cursor++;
          if (next == _cr && cursor < len && bytes[cursor] == _lf) cursor++;
          break;
        }
        if (singleCharDelim && next == firstDelim) {
          cursor++;
        } else if (!singleCharDelim &&
            _matchDelim(bytes, cursor, delimBytes, delimLen, len)) {
          cursor += delimLen;
        }
      }

      rowIndex++;

      // Trim pre-sized row if fewer cells than expected
      final row = (colCount > 0 && cellIdx < colCount)
          ? currentRow.sublist(0, cellIdx)
          : currentRow;

      // A row of a single empty field is an empty line per RFC 4180.
      if (skipEmpty && cellIdx == 1) {
        final only = row[0];
        if (only == null || only == '') continue;
      }

      // Skip leading rows (a preamble) before the header row is read.
      if (skipped < skipRows) {
        skipped++;
        continue;
      }

      if (isHeaderRow) {
        headers = List<String>.generate(row.length, (i) => row[i] as String);
        headerDone = true;
        colCount = headers.length;
        headerSink?.addAll(headers);
        continue;
      }

      // Stop once the data-row limit is reached.
      if (maxRows != null && dataCount >= maxRows) break outerLoop;

      if (colCount < 0) colCount = cellIdx;
      rows.add(row);
      dataCount++;
    }

    return rows;
  }

  /// Decode all fields as strings (no type inference overhead).
  ///
  /// Follows the same structural semantics as [decode] (empty lines,
  /// quote handling, [CsvConfig.skipEmptyLines], [CsvConfig.hasHeader],
  /// [CsvConfig.strict]); it only skips typing and
  /// [CsvConfig.decoderTransform].
  List<List<String>> decodeStrings(String input, CsvConfig config) {
    if (input.isEmpty) return [];

    final bytes = input.codeUnits;
    final len = bytes.length;
    final delimBytes = config.fieldDelimiter.codeUnits;
    final delimLen = delimBytes.length;
    final firstDelim = delimBytes[0];
    final singleCharDelim = delimLen == 1;
    final quoteCode = config.quoteCharacter.codeUnitAt(0);
    final escapeCode = config.escapeCharacter.codeUnitAt(0);
    final skipEmpty = config.skipEmptyLines;
    final skipSpace = config.skipInitialSpace;
    final trimFields = config.trimFields;
    final hasHeader = config.hasHeader;
    final strict = config.strict;
    final hasComment = config.comment != null && config.comment!.isNotEmpty;
    final commentCode = hasComment ? config.comment!.codeUnitAt(0) : -1;
    final skipRows = config.skipRows;
    final maxRows = config.maxRows;

    final rows = <List<String>>[];
    var headerDone = false;
    var cursor = 0;
    var colCount = -1;
    var rowIndex = 0;
    var skipped = 0;
    var dataCount = 0;

    if (len > 0 && bytes[0] == _bom) cursor = 1;

    while (cursor < len) {
      // Comment line: drop the whole physical line before parsing it.
      if (hasComment && bytes[cursor] == commentCode) {
        cursor++;
        while (cursor < len && bytes[cursor] != _lf && bytes[cursor] != _cr) {
          cursor++;
        }
        if (cursor < len) {
          final term = bytes[cursor];
          cursor++;
          if (term == _cr && cursor < len && bytes[cursor] == _lf) cursor++;
        }
        rowIndex++;
        continue;
      }

      // Fast path: zero-length line skipped under skipEmptyLines. When not
      // skipping, fall through so the cell loop reads it as one empty field.
      final rowCh = bytes[cursor];
      if (rowCh <= _cr && (rowCh == _cr || rowCh == _lf)) {
        if (skipEmpty) {
          cursor++;
          if (rowCh == _cr && cursor < len && bytes[cursor] == _lf) cursor++;
          rowIndex++;
          continue;
        }
      }

      final currentRow = colCount > 0
          ? List<String>.generate(colCount, (_) => '', growable: true)
          : <String>[];
      var cellIdx = 0;

      while (true) {
        if (cursor >= len) {
          _addStr(currentRow, cellIdx, colCount, '');
          cellIdx++;
          break;
        }

        if (skipSpace) {
          while (cursor < len && bytes[cursor] == _space) {
            cursor++;
          }
          if (cursor >= len) continue;
        }
        final ch = bytes[cursor];

        if (ch <= _cr && (ch == _cr || ch == _lf)) {
          _addStr(currentRow, cellIdx, colCount, '');
          cellIdx++;
          cursor++;
          if (ch == _cr && cursor < len && bytes[cursor] == _lf) cursor++;
          break;
        }

        if (ch == quoteCode) {
          // --- Quoted field ---
          cursor++;
          final start = cursor;
          List<int>? escapePositions;
          var closed = false;
          while (cursor < len) {
            final c = bytes[cursor];
            if (c == escapeCode &&
                cursor + 1 < len &&
                bytes[cursor + 1] == quoteCode) {
              (escapePositions ??= []).add(cursor - start);
              cursor += 2;
            } else if (c == quoteCode) {
              cursor++;
              closed = true;
              break;
            } else {
              cursor++;
            }
          }
          if (!closed && strict) {
            throw CsvParseException(
              'Unterminated quoted field',
              row: rowIndex,
              column: cellIdx,
              offset: start - 1,
            );
          }
          String value = input.substring(start, closed ? cursor - 1 : cursor);
          if (escapePositions != null) {
            for (var i = escapePositions.length - 1; i >= 0; i--) {
              value = value.replaceRange(
                escapePositions[i],
                escapePositions[i] + 1,
                '',
              );
            }
          }
          // Text after the closing quote up to the next boundary is
          // appended to the field (Excel behavior); strict mode throws.
          if (closed && cursor < len) {
            final after = bytes[cursor];
            final atBoundary =
                (after <= _cr && (after == _cr || after == _lf)) ||
                (singleCharDelim
                    ? after == firstDelim
                    : _matchDelim(bytes, cursor, delimBytes, delimLen, len));
            if (!atBoundary) {
              if (strict) {
                throw CsvParseException(
                  'Unexpected character after closing quote',
                  row: rowIndex,
                  column: cellIdx,
                  offset: cursor,
                );
              }
              final junkStart = cursor;
              while (cursor < len) {
                final c = bytes[cursor];
                if (c == firstDelim) {
                  if (singleCharDelim ||
                      _matchDelim(bytes, cursor, delimBytes, delimLen, len)) {
                    break;
                  }
                } else if (c <= _cr && (c == _lf || c == _cr)) {
                  break;
                }
                cursor++;
              }
              value = value + input.substring(junkStart, cursor);
            }
          }
          _addStr(currentRow, cellIdx, colCount, value);
          cellIdx++;
        } else {
          // --- Unquoted field ---
          final start = cursor;
          while (cursor < len) {
            final c = bytes[cursor];
            if (c == firstDelim) {
              if (singleCharDelim ||
                  _matchDelim(bytes, cursor, delimBytes, delimLen, len)) {
                break;
              }
            } else if (c <= _cr && (c == _lf || c == _cr)) {
              break;
            }
            cursor++;
          }
          final raw = input.substring(start, cursor);
          final value = trimFields ? raw.trim() : raw;
          _addStr(currentRow, cellIdx, colCount, value);
          cellIdx++;
        }

        // After cell: consume delimiter or end row
        if (cursor >= len) break;
        final next = bytes[cursor];
        if (next <= _cr && (next == _cr || next == _lf)) {
          cursor++;
          if (next == _cr && cursor < len && bytes[cursor] == _lf) cursor++;
          break;
        }
        if (singleCharDelim && next == firstDelim) {
          cursor++;
        } else if (!singleCharDelim &&
            _matchDelim(bytes, cursor, delimBytes, delimLen, len)) {
          cursor += delimLen;
        }
      }

      rowIndex++;

      final row = (colCount > 0 && cellIdx < colCount)
          ? currentRow.sublist(0, cellIdx)
          : currentRow;

      // A row of a single empty field is an empty line per RFC 4180.
      if (skipEmpty && cellIdx == 1 && row[0].isEmpty) continue;

      // Skip leading rows (a preamble) before the header row is read.
      if (skipped < skipRows) {
        skipped++;
        continue;
      }

      if (hasHeader && !headerDone) {
        headerDone = true;
        colCount = row.length;
        continue;
      }

      // Stop once the data-row limit is reached.
      if (maxRows != null && dataCount >= maxRows) break;

      if (colCount < 0) colCount = cellIdx;
      rows.add(row);
      dataCount++;
    }

    return rows;
  }

  // --- Helpers (static for inlining) ---

  static bool _matchDelim(
    List<int> bytes,
    int pos,
    List<int> delimBytes,
    int delimLen,
    int totalLen,
  ) {
    if (pos + delimLen > totalLen) return false;
    for (var i = 0; i < delimLen; i++) {
      if (bytes[pos + i] != delimBytes[i]) return false;
    }
    return true;
  }

  /// Check if bytes match multi-char delimiter at position.
  static bool matchDelimiter(
    List<int> bytes,
    int pos,
    List<int> delimBytes,
    int delimLen,
    int totalLen,
  ) => _matchDelim(bytes, pos, delimBytes, delimLen, totalLen);

  /// Check if current position is a field delimiter.
  static bool isDelimiterAt(
    List<int> bytes,
    int pos,
    bool singleCharDelim,
    int firstDelim,
    List<int> delimBytes,
    int delimLen,
    int totalLen,
  ) {
    if (singleCharDelim) return bytes[pos] == firstDelim;
    return bytes[pos] == firstDelim &&
        _matchDelim(bytes, pos, delimBytes, delimLen, totalLen);
  }

  /// Infer a dynamic type from a string value.
  ///
  /// This is the shared inference used by every typed decode path. Rules:
  ///
  /// - `''` reads as `null`; `true`/`false` (lowercase only) read as bool.
  /// - Integers and doubles (including scientific notation) are parsed.
  /// - Data-loss guards keep identifier-like values as text: leading zeros
  ///   (`007`), a leading plus sign (`+1`), surrounding whitespace, digit
  ///   runs longer than 15 (exact on VM but not on the web), and values
  ///   that would parse to a non-finite double (`1e999`).
  /// - With [parseDates], a value still reading as text is parsed as an
  ///   ISO-8601 date or date-time when it matches [tryParseIsoDateTime].
  static dynamic inferType(
    String value, {
    bool parseDates = false,
    CsvDateOrder dateOrder = CsvDateOrder.iso,
    Map<String, int> monthNames = const {},
    Set<String> nullValues = const <String>{},
    Map<String, bool> boolValues = const <String, bool>{},
  }) {
    var inferred = _inferScalar(value);
    // Only a value that read as text is eligible, so a numeric-looking entry
    // in nullValues or boolValues has no effect. The batch loop applies the
    // same rule.
    if (inferred is String && nullValues.contains(inferred)) return null;
    if (inferred is String && boolValues.isNotEmpty) {
      inferred = boolValues[inferred] ?? inferred;
    }
    if (parseDates && inferred is String) {
      return tryParseDate(inferred, dateOrder, monthNames: monthNames) ??
          inferred;
    }
    return inferred;
  }

  /// Parses [value] as an ISO-8601 date or date-time, or returns `null` when
  /// it is not one.
  ///
  /// The value must start with `YYYY-MM-DD`, and a time part may follow after
  /// a `T` or a space (`HH`, `HH:mm`, or `HH:mm:ss`, with optional fractional
  /// seconds and a `Z` or numeric offset).
  ///
  /// This is deliberately stricter than [DateTime.parse], which accepts
  /// unpunctuated runs such as `20240131` that are far more likely to be
  /// identifiers than dates, and which silently rolls impossible values over
  /// (`2024-13-45` becomes 2025-02-14). Every field is range-checked first, so
  /// an impossible date or time stays text instead of becoming the wrong one.
  static DateTime? tryParseIsoDateTime(String value) {
    final len = value.length;
    // 'YYYY-MM-DD' at the shortest; a fractional offset date-time fits in 32.
    if (len < 10 || len > 40) return null;
    if (value.codeUnitAt(4) != _minus || value.codeUnitAt(7) != _minus) {
      return null;
    }
    final year = _twoOrFourDigits(value, 0, 4);
    final month = _twoOrFourDigits(value, 5, 7);
    final day = _twoOrFourDigits(value, 8, 10);
    if (year < 0 || month < 1 || month > 12) return null;
    if (day < 1 || day > _daysInMonth(year, month)) return null;

    if (len > 10) {
      final sep = value.codeUnitAt(10);
      if ((sep != _upperT && sep != _space) || len < 13) return null;
      final hour = _twoOrFourDigits(value, 11, 13);
      if (hour < 0 || hour > 23) return null;
      if (len > 13 && value.codeUnitAt(13) == _colon) {
        if (len < 16) return null;
        final minute = _twoOrFourDigits(value, 14, 16);
        if (minute < 0 || minute > 59) return null;
        if (len > 16 && value.codeUnitAt(16) == _colon) {
          if (len < 19) return null;
          final second = _twoOrFourDigits(value, 17, 19);
          if (second < 0 || second > 59) return null;
        }
      } else if (len > 13) {
        // Unpunctuated time (T0930): rejected, as the date part is.
        final c = value.codeUnitAt(13);
        if (c >= _zero && c <= _nine) return null;
      }
    }
    return DateTime.tryParse(value);
  }

  /// Parses [value] as a date, honouring [order] for the ambiguous numeric
  /// forms and always accepting ISO-8601.
  ///
  /// This is the one place dates are resolved, so the batch and streaming
  /// decoders cannot disagree about what a field means.
  static DateTime? tryParseDate(
    String value,
    CsvDateOrder order, {
    Map<String, int> monthNames = const {},
  }) {
    final iso = tryParseIsoDateTime(value);
    if (iso != null) return iso;
    if (order == CsvDateOrder.iso) return null;
    return _tryParseOrderedDate(
          value,
          dayFirst: order == CsvDateOrder.dayFirst,
        ) ??
        _tryParseNamedMonthDate(value, monthNames);
  }

  /// English month names and their common abbreviations, keyed lowercase.
  static const Map<String, int> _monthNames = {
    'jan': 1,
    'january': 1,
    'feb': 2,
    'february': 2,
    'mar': 3,
    'march': 3,
    'apr': 4,
    'april': 4,
    'may': 5,
    'jun': 6,
    'june': 6,
    'jul': 7,
    'july': 7,
    'aug': 8,
    'august': 8,
    'sep': 9,
    'sept': 9,
    'september': 9,
    'oct': 10,
    'october': 10,
    'nov': 11,
    'november': 11,
    'dec': 12,
    'december': 12,
  };

  static final RegExp _dateTokenSplit = RegExp(r'[\s-]+');
  static final RegExp _ordinalDay = RegExp(
    r'^(\d{1,2})(st|nd|rd|th)?$',
    caseSensitive: false,
  );

  /// Parses a date that names its month in English: `3 April 2024`,
  /// `April 3, 2024`, `03-Apr-2024`, `3rd Apr 24`, each optionally followed by
  /// `HH:mm` or `HH:mm:ss`.
  ///
  /// The month name makes the order explicit, so these are never ambiguous.
  /// Every field is range-checked like the numeric forms.
  static DateTime? _tryParseNamedMonthDate(
    String value,
    Map<String, int> extraNames,
  ) {
    if (value.length < 8 || value.length > 40) return null;
    final tokens = value
        .replaceAll(',', ' ')
        .split(_dateTokenSplit)
        .where((t) => t.isNotEmpty)
        .toList();

    var hour = 0, minute = 0, second = 0;
    if (tokens.length == 4 && tokens.last.contains(':')) {
      final t = tokens.removeLast().split(':');
      if (t.length < 2 || t.length > 3) return null;
      hour = _allDigits(t[0], 1, 2);
      minute = _allDigits(t[1], 2, 2);
      second = t.length == 3 ? _allDigits(t[2], 2, 2) : 0;
      if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return null;
      if (second < 0 || second > 59) return null;
    }
    if (tokens.length != 3) return null;

    // Either the day or the month comes first; the name says which is which.
    final int month;
    final String dayText;
    // A caller's own names are consulted first, so a locale can override a
    // spelling English also uses (French "mai" against English "may").
    int? named(String token) {
      final key = token.toLowerCase();
      return extraNames[key] ?? _monthNames[key];
    }

    final nameSecond = named(tokens[1]);
    final nameFirst = named(tokens[0]);
    if (nameSecond != null) {
      month = nameSecond;
      dayText = tokens[0];
    } else if (nameFirst != null) {
      month = nameFirst;
      dayText = tokens[1];
    } else {
      return null;
    }

    final ordinal = _ordinalDay.firstMatch(dayText);
    if (ordinal == null) return null;
    final day = int.parse(ordinal.group(1)!);

    final yearText = tokens[2];
    final year = _allDigits(yearText, 2, 4);
    if (year < 0 || yearText.length == 3) return null;
    final fullYear = yearText.length == 2
        ? (year <= 68 ? 2000 + year : 1900 + year)
        : year;
    if (day < 1 || day > _daysInMonth(fullYear, month)) return null;
    return DateTime(fullYear, month, day, hour, minute, second);
  }

  /// Parses `d/m/y` or `m/d/y` with `/`, `-` or `.` as the separator, and an
  /// optional `HH:mm` or `HH:mm:ss` time after a space.
  ///
  /// Day and month may be one or two digits. A two-digit year follows the
  /// spreadsheet convention: 00 to 68 is 2000s, 69 to 99 is 1900s. Every field
  /// is range-checked, so an impossible date stays text rather than rolling
  /// over into the wrong one.
  static DateTime? _tryParseOrderedDate(
    String value, {
    required bool dayFirst,
  }) {
    if (value.length < 6 || value.length > 25) return null;

    // Split the date from an optional time part.
    var datePart = value;
    var timePart = '';
    final space = value.indexOf(' ');
    if (space >= 0) {
      datePart = value.substring(0, space);
      timePart = value.substring(space + 1);
      if (timePart.isEmpty) return null;
    }

    // One separator character, used consistently across both positions.
    var sep = 0;
    for (final c in const [_slash, _minus, _dot]) {
      if (datePart.indexOf(String.fromCharCode(c)) > 0) {
        sep = c;
        break;
      }
    }
    if (sep == 0) return null;
    final fields = datePart.split(String.fromCharCode(sep));
    if (fields.length != 3) return null;

    final first = _allDigits(fields[0], 1, 2);
    final second = _allDigits(fields[1], 1, 2);
    final year = _allDigits(fields[2], 2, 4);
    if (first < 0 || second < 0 || year < 0) return null;
    if (fields[2].length == 3) return null;

    final day = dayFirst ? first : second;
    final month = dayFirst ? second : first;
    final fullYear = fields[2].length == 2
        ? (year <= 68 ? 2000 + year : 1900 + year)
        : year;
    if (month < 1 || month > 12) return null;
    if (day < 1 || day > _daysInMonth(fullYear, month)) return null;

    var hour = 0, minute = 0, second2 = 0;
    if (timePart.isNotEmpty) {
      final t = timePart.split(':');
      if (t.length < 2 || t.length > 3) return null;
      hour = _allDigits(t[0], 1, 2);
      minute = _allDigits(t[1], 2, 2);
      second2 = t.length == 3 ? _allDigits(t[2], 2, 2) : 0;
      if (hour < 0 || hour > 23) return null;
      if (minute < 0 || minute > 59) return null;
      if (second2 < 0 || second2 > 59) return null;
    }
    return DateTime(fullYear, month, day, hour, minute, second2);
  }

  /// Reads [text] as a decimal number when its length is between [minLen] and
  /// [maxLen] and every character is a digit, or `-1` otherwise.
  static int _allDigits(String text, int minLen, int maxLen) {
    if (text.length < minLen || text.length > maxLen) return -1;
    var n = 0;
    for (var i = 0; i < text.length; i++) {
      final c = text.codeUnitAt(i);
      if (c < _zero || c > _nine) return -1;
      n = n * 10 + (c - _zero);
    }
    return n;
  }

  /// Reads [start] (inclusive) to [end] (exclusive) as a decimal number, or
  /// `-1` when any character in that span is not a digit.
  static int _twoOrFourDigits(String value, int start, int end) {
    var n = 0;
    for (var i = start; i < end; i++) {
      final c = value.codeUnitAt(i);
      if (c < _zero || c > _nine) return -1;
      n = n * 10 + (c - _zero);
    }
    return n;
  }

  /// Number of days in [month] of [year], honouring leap years.
  static int _daysInMonth(int year, int month) {
    if (month == 2) {
      final leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
      return leap ? 29 : 28;
    }
    return (month == 4 || month == 6 || month == 9 || month == 11) ? 30 : 31;
  }

  /// Numeric, boolean, and empty-field inference, before any date handling.
  static dynamic _inferScalar(String value) {
    if (value.isEmpty) return null;
    if (value == 'true') return true;
    if (value == 'false') return false;

    final bytes = value.codeUnits;
    final len = bytes.length;
    final first = bytes[0];
    if (first != _minus && (first < _zero || first > _nine)) return value;

    var hasDot = false;
    var hasExp = false;
    var digits = 0;
    for (var i = 0; i < len; i++) {
      final c = bytes[i];
      if (c >= _zero && c <= _nine) {
        digits++;
      } else if (c == _dot) {
        hasDot = true;
      } else if (c == _lowerE || c == _upperE) {
        if (i == 0) return value;
        hasExp = true;
      } else if (c == _plus || c == _minus) {
        // Sign characters are validated by the final parse.
      } else {
        return value;
      }
    }

    // Data-loss guard: a multi-digit run starting with 0 stays text.
    final digitIdx = first == _minus ? 1 : 0;
    if (digitIdx + 1 < len &&
        bytes[digitIdx] == _zero &&
        bytes[digitIdx + 1] >= _zero &&
        bytes[digitIdx + 1] <= _nine) {
      return value;
    }

    if (hasDot || hasExp) {
      final d = double.tryParse(value);
      return (d != null && d.isFinite) ? d : value;
    }
    if (digits > 15) return value;
    return int.tryParse(value) ?? value;
  }

  // Add cell to pre-sized or growing row
  static void _addCell(
    List<dynamic> row,
    int idx,
    int colCount,
    dynamic value,
  ) {
    if (colCount > 0 && idx < colCount) {
      row[idx] = value;
    } else {
      row.add(value);
    }
  }

  static void _addStr(List<String> row, int idx, int colCount, String value) {
    if (colCount > 0 && idx < colCount) {
      row[idx] = value;
    } else {
      row.add(value);
    }
  }
}
