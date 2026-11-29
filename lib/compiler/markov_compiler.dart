import '../domain/markov.dart';
import '../domain/turing.dart';
import 'machine_builder.dart';
import 'machine_optimizer.dart';

/// Compiles once for all words over Σ. The result contains ONLY δ transitions.
/// Tape invariant: σ w λλ…; the end is the first blank, not a delimiter.
class MarkovToTuringCompiler {
  TuringMachine compile(MarkovProgram program) {
    final fast = _singleSymbol(program);
    return MachineOptimizer().optimize(
      fast ?? _compile(program, compact: true),
    );
  }

  TuringMachine? _singleSymbol(MarkovProgram program) {
    if (program.rules.length != 1) return null;
    final rule = program.rules.single;
    if (rule.terminal ||
        rule.left.length != 1 ||
        rule.right.length != 1 ||
        rule.left.single == rule.right.single) {
      return null;
    }
    final b = TuringMachineBuilder();
    final start = b.state('Начало', 'Прочитать σ и перейти к первому символу');
    final scan = b.state(
      'Замена символа',
      'Один проход: заменить все ${TapeSymbol.label(rule.left.single)} на ${TapeSymbol.label(rule.right.single)}',
      rule.id,
    );
    final halt = b.state('Завершение', 'Все вхождения заменены');
    b.add(start, TapeSymbol.left, scan, TapeSymbol.left, Direction.right);
    for (final symbol in program.alphabet) {
      b.add(
        scan,
        symbol,
        scan,
        symbol == rule.left.single ? rule.right.single : symbol,
        Direction.right,
      );
    }
    b.add(scan, TapeSymbol.blank, halt, TapeSymbol.blank, Direction.stay);
    return b.build(program.inputAlphabet, program.alphabet, start, {halt});
  }

  /// Reference path, also used to regression-test safe optimizations.
  TuringMachine compileUniversal(MarkovProgram program) =>
      _compile(program, compact: false);

  TuringMachine _compile(MarkovProgram program, {required bool compact}) {
    final b = TuringMachineBuilder();
    final a = program.alphabet;
    const l = TapeSymbol.left, r = TapeSymbol.blank, blank = TapeSymbol.blank;
    const L = Direction.left, R = Direction.right, S = Direction.stay;
    final anchors = [l, ...a].map(TapeSymbol.anchor).toList();
    final done = b.state('Завершение', 'Нет применимых правил');
    final terminal = b.state(
      'Завершение',
      'Выполнена заключительная подстановка',
    );
    final entries = [
      for (final rule in program.rules)
        b.state('Выбор правила', 'Начало проверки правила ${rule.id}', rule.id),
    ];
    final first = entries.isEmpty ? done : entries.first;
    final start = b.state('Начало', 'Прочитать σ и перейти к первому символу');
    b.add(start, l, first, l, R);

    for (var index = 0; index < program.rules.length; index++) {
      final rule = program.rules[index];
      if (compact && (rule.left.length - rule.right.length).abs() <= 1) {
        _compactRule(
          b,
          a,
          rule,
          entries[index],
          first,
          index + 1 < entries.length ? entries[index + 1] : done,
          index + 1 == entries.length,
          terminal,
        );
        continue;
      }
      int state(String phase, String text) => b.state(phase, text, rule.id);
      final rewind = state('Возврат', 'Вернуться к маркеру начала σ');
      for (final s in a) {
        b.add(rewind, s, rewind, s, L);
      }
      b.add(rewind, l, rule.terminal ? terminal : first, l, R);
      // For an equal-length match the search head is already on the last
      // symbol. Rewrite it immediately, then write the remaining cells leftward.
      final overwrite =
          rule.left.isNotEmpty && rule.left.length == rule.right.length;
      var afterMatch = rewind;
      if (overwrite) {
        for (var k = 0; k < rule.left.length - 1; k++) {
          final write = state('Подстановка', 'Перезаписать ячейку ${k + 1}');
          b.add(write, rule.left[k], afterMatch, rule.right[k], L);
          afterMatch = write;
        }
      } else {
        final mark = state(
          'Подстановка',
          'Начать перезапись и отметить опору перед сдвигом',
        );
        final restore = state('Возврат', 'Снять метку опорного символа');
        for (final anchor in anchors) {
          b.add(restore, anchor, rewind, TapeSymbol.unanchor(anchor), S);
        }

        // Each operation starts on the marked predecessor and ends there.
        // Overwrite the shared prefix, then shift only for the length difference.
        final sharedLength = rule.left.length < rule.right.length
            ? rule.left.length
            : rule.right.length;
        var continuation = restore;
        final operations = <(bool, int)>[
          for (var n = sharedLength; n < rule.left.length; n++) (true, 0),
          for (final s in rule.right.skip(sharedLength).toList().reversed)
            (false, s),
        ];
        for (final operation in operations.reversed) {
          final start = state(
            operation.$1 ? 'Удаление' : 'Вставка',
            operation.$1
                ? 'Удалить символ после опоры'
                : 'Вставить ${TapeSymbol.label(operation.$2)} после опоры',
          );
          final home = state('Сдвиг', 'Вернуться к отмеченному символу');
          for (final s in {...a, l, blank}) {
            b.add(home, s, home, s, L);
          }
          for (final anchor in anchors) {
            b.add(home, anchor, continuation, anchor, S);
          }
          final work = state(
            'Сдвиг',
            operation.$1
                ? 'Начало сдвига хвоста влево'
                : 'Начало сдвига хвоста вправо',
          );
          for (final anchor in anchors) {
            b.add(start, anchor, work, anchor, R);
          }
          if (operation.$1) {
            // A blank hole moves right: carry source symbol in finite control,
            // write it one cell left. The first blank ends the shift; no right marker.
            final read = state(
              'Сдвиг влево',
              'Прочитать следующий символ хвоста',
            );
            for (final s in a) {
              b.add(work, s, read, blank, R);
            }
            for (final s in [...a, r]) {
              final write = state(
                'Сдвиг влево',
                'Перенести ${TapeSymbol.label(s)} на одну ячейку влево',
              );
              final advance = state(
                'Сдвиг влево',
                'Пройти освобождённую ячейку',
              );
              b.add(read, s, write, blank, L);
              b.add(write, blank, advance, s, R);
              b.add(
                advance,
                blank,
                s == r ? home : read,
                blank,
                s == r ? L : R,
              );
            }
          } else {
            // Carry one symbol in the state; the first blank receives the final carry.
            final carries = {
              for (final s in a)
                s: state(
                  'Сдвиг вправо',
                  'Перенести ${TapeSymbol.label(s)} вправо',
                ),
            };
            final end = state(
              'Сдвиг вправо',
              'Завершить сдвиг на пустой ячейке',
            );
            void fill(int q, int carried) {
              for (final s in a) {
                b.add(q, s, carries[s]!, carried, R);
              }
              b.add(q, r, end, carried, R);
            }

            fill(work, operation.$2);
            for (final entry in carries.entries) {
              fill(entry.value, entry.key);
            }
            b.add(end, blank, home, r, L);
          }
          continuation = start;
        }
        if (sharedLength == 0) {
          for (final s in [l, ...a]) {
            b.add(mark, s, continuation, TapeSymbol.anchor(s), S);
          }
        } else {
          for (var k = sharedLength - 1; k >= 0; k--) {
            final write = state('Подстановка', 'Перезаписать ячейку ${k + 1}');
            final isAnchor = k == sharedLength - 1;
            b.add(
              write,
              rule.left[k],
              continuation,
              isAnchor ? TapeSymbol.anchor(rule.right[k]) : rule.right[k],
              isAnchor ? S : R,
            );
            continuation = write;
          }
          for (final s in [l, ...a]) {
            b.add(mark, s, continuation, s, R);
          }
        }
        afterMatch = mark;
      }

      // KMP prefix automaton is expanded at COMPILE TIME. At runtime each
      // inspected character is a single δ transition. The first full match
      // encountered has the leftmost starting position (fixed pattern length).
      if (rule.left.isEmpty) {
        for (final s in [...a, r]) {
          b.add(entries[index], s, afterMatch, s, L);
        }
      } else {
        final m = rule.left.length;
        final search = [
          entries[index],
          for (var k = 1; k < m; k++)
            state('Поиск', 'Совпало $k из $m символов образца'),
        ];
        final rewindMatch = [
          for (var k = 0; !overwrite && k < m; k++)
            state('Совпадение', 'Вернуться к опоре: осталось ${m - k} ячеек'),
        ];
        for (var k = 0; k < rewindMatch.length; k++) {
          for (final s in a) {
            b.add(
              rewindMatch[k],
              s,
              k + 1 == m ? afterMatch : rewindMatch[k + 1],
              s,
              L,
            );
          }
        }
        final next = index + 1 < entries.length ? entries[index + 1] : done;
        final failure = state(
          'Выбор правила',
          'Образец не найден; вернуться к началу для следующего правила',
        );
        for (final s in a) {
          b.add(failure, s, failure, s, L);
        }
        b.add(failure, l, next, l, R);
        final prefix = List<int>.filled(m, 0);
        for (var i = 1; i < m; i++) {
          var j = prefix[i - 1];
          while (j > 0 && rule.left[i] != rule.left[j]) {
            j = prefix[j - 1];
          }
          if (rule.left[i] == rule.left[j]) j++;
          prefix[i] = j;
        }
        for (var k = 0; k < m; k++) {
          b.add(search[k], r, failure, r, L);
          for (final s in a) {
            var matched = k;
            while (matched > 0 && rule.left[matched] != s) {
              matched = prefix[matched - 1];
            }
            if (rule.left[matched] == s) matched++;
            if (matched < m) {
              b.add(search[k], s, search[matched], s, R);
            } else if (overwrite) {
              b.add(search[k], s, afterMatch, rule.right.last, L);
            } else {
              b.add(search[k], s, rewindMatch.first, s, S);
            }
          }
        }
      }
    }
    return b.build(program.inputAlphabet, a, start, {done, terminal});
  }

  /// A local rewrite for |RHS|-|LHS| in {-1, 0, 1}. No technical
  /// markers: equal-length substitutions overwrite the match; otherwise
  /// overwrite the common length and shift the suffix exactly once.
  /// At entry the head is on the first word cell (possibly blank).
  void _compactRule(
    TuringMachineBuilder b,
    List<int> a,
    Rule rule,
    int entry,
    int first,
    int next,
    bool lastRule,
    int terminal,
  ) {
    const l = TapeSymbol.left, blank = TapeSymbol.blank;
    const L = Direction.left, R = Direction.right, S = Direction.stay;
    final m = rule.left.length, n = rule.right.length;
    int state(String phase, String text) => b.state(phase, text, rule.id);

    // On success always restart from the first rule, unless terminal.
    // Blank is allowed here because deletion ends at the new right boundary.
    final success = rule.terminal
        ? terminal
        : state('Возврат', 'Вернуться к началу после подстановки');
    final finishMove = rule.terminal ? S : L;
    if (!rule.terminal) {
      for (final s in [...a, blank]) {
        b.add(success, s, success, s, L);
      }
      b.add(success, l, first, l, R);
    }

    if (m == 0 && n == 0) {
      for (final s in [...a, blank]) {
        b.add(entry, s, rule.terminal ? terminal : first, s, S);
      }
      return;
    }

    // The following transition is emitted only after the complete leftmost
    // match has been found. For an empty pattern the match is at offset zero.
    late final void Function(int, int) found;
    if (m == n) {
      // Write the last symbol on the successful search transition itself,
      // then walk left through the remaining, already verified match.
      var continuation = success;
      for (var k = 0; k < m - 1; k++) {
        final q = state('Подстановка', 'Перезаписать символ ${k + 1}');
        b.add(
          q, rule.left[k], continuation, rule.right[k], k == 0 ? finishMove : L,
        );
        continuation = q;
      }
      final target = continuation;
      found = (q, s) =>
          b.add(q, s, target, rule.right.last, m == 1 ? finishMove : L);
    } else {
      late final int shift;
      if (n > m) {
        // Insert one extra RHS symbol; carry the displaced symbol in finite
        // control until the first blank. The prefix is already overwritten.
        final carries = {
          for (final s in a)
            s: state('Сдвиг вправо', 'Перенести ${TapeSymbol.label(s)}'),
        };
        for (final c in carries.entries) {
          for (final s in a) {
            b.add(c.value, s, carries[s]!, c.key, R);
          }
          b.add(c.value, blank, success, c.key, finishMove);
        }
        shift = carries[rule.right.last]!;
      } else {
        // Delete the last matched symbol. A single blank hole moves right;
        // the first original blank ends the shift. No suffix symbol is lost.
        shift = state('Удаление', 'Освободить последнюю ячейку образца');
        final read = state('Сдвиг влево', 'Прочитать символ хвоста');
        final advance = state('Сдвиг влево', 'Перейти через пустую ячейку');
        b.add(shift, rule.left.last, read, blank, R);
        for (final s in a) {
          final write = state('Сдвиг влево', 'Перенести ${TapeSymbol.label(s)}');
          b.add(read, s, write, blank, L);
          b.add(write, blank, advance, s, R);
        }
        b.add(advance, blank, read, blank, R);
        b.add(read, blank, success, blank, finishMove);
      }
      // After a complete match, return to its first cell without modifying
      // the tape. Then overwrite the common prefix left-to-right.
      var overwrite = shift;
      final common = m < n ? m : n;
      for (var k = common - 1; k >= 0; k--) {
        final q = state('Подстановка', 'Перезаписать символ ${k + 1}');
        b.add(q, rule.left[k], overwrite, rule.right[k], R);
        overwrite = q;
      }
      var back = overwrite;
      for (var k = 1; k < m - 1; k++) {
        final q = state('Совпадение', 'Вернуться к началу образца');
        b.add(q, rule.left[k], back, rule.left[k], L);
        back = q;
      }
      final target = back;
      if (m <= 1) {
        // The head is already at the start; fuse the first rewrite/delete
        // transition into the successful search transition when possible.
        found = (q, s) {
          final t = b.transitions[(target, s)]!;
          b.add(q, s, t.to, t.write, t.move);
        };
      } else {
        found = (q, s) => b.add(q, s, target, s, L);
      }
    }

    if (m == 0) {
      for (final s in [...a, blank]) {
        found(entry, s);
      }
      return;
    }

    // KMP is constructed at compile time. Search runs left to right and
    // accepts the first complete occurrence; it never consults another rule
    // before exhausting this one's search.
    final search = [
      entry,
      for (var k = 1; k < m; k++)
        state('Поиск', 'Совпало $k из $m символов образца'),
    ];
    final failure = lastRule
        ? next
        : state('Выбор правила', 'Образец не найден; перейти к следующему');
    if (!lastRule) {
      for (final s in a) {
        b.add(failure, s, failure, s, L);
      }
      b.add(failure, l, next, l, R);
    }
    final prefix = List<int>.filled(m, 0);
    for (var i = 1; i < m; i++) {
      var j = prefix[i - 1];
      while (j > 0 && rule.left[i] != rule.left[j]) {
        j = prefix[j - 1];
      }
      if (rule.left[i] == rule.left[j]) j++;
      prefix[i] = j;
    }
    for (var k = 0; k < m; k++) {
      b.add(search[k], blank, failure, blank, lastRule ? S : L);
      for (final s in a) {
        var matched = k;
        while (matched > 0 && rule.left[matched] != s) {
          matched = prefix[matched - 1];
        }
        if (rule.left[matched] == s) matched++;
        if (matched == m) {
          found(search[k], s);
        } else {
          b.add(search[k], s, search[matched], s, R);
        }
      }
    }
  }
}
