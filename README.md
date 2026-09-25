# SwiftTaskParser

In `essay mon`, **mon** can mean Monday. In `Préparer mon exposé`, it means “my”. A task parser that treats both as dates quietly changes the title.

![The French phrase Préparer mon exposé stays intact. The parser reads demain as tomorrow and de 14h à 16h as a two-hour time range.](parse.svg)

This [Foundation parser](Sources/SwiftTaskParser/NaturalLanguageDateParser.swift) uses the input language to recognize dates, times, durations and priority. It runs locally and returns the original text ranges so an editor can highlight each match.

| Language | Input | Title | Schedule |
| --- | --- | --- | --- |
| EN | `Review notes tomorrow at 3pm !!` | Review notes | Tomorrow at 15:00, medium priority |
| FR | `Préparer mon exposé demain de 14h à 16h` | Préparer mon exposé | Tomorrow, 14:00–16:00 |
| ES | `Examen mañana a las 3` | Examen | Tomorrow at 15:00 |
| PT | `Prova amanhã às 9 da manhã` | Prova | Tomorrow at 09:00 |
| DE | `Mathe morgen um 15 Uhr` | Mathe | Tomorrow at 15:00 |
| NL | `Wiskunde om 3 uur` | Wiskunde | 15:00 |

## Usage

Add this directory as a local Swift package in Xcode and link the `SwiftTaskParser` library to your target.

```swift
import Foundation
import SwiftTaskParser

let english = NaturalLanguageDateParser(languageCode: "en", locale: Locale(identifier: "en_US"))
let text = "Review notes tomorrow at 3pm !!"
let task = english.parse(text)

print(task.cleanedTitle)                        // Review notes
print(task.highlights.map { String(text[$0.range]) })
// ["tomorrow", "at 3pm", "!!"]

let french = NaturalLanguageDateParser(languageCode: "fr", locale: Locale(identifier: "fr_FR"))
let meeting = french.parse("Préparer mon exposé demain de 14h à 16h")

print(meeting.cleanedTitle)                     // Préparer mon exposé
if let minutes = meeting.durationMinutes {
    print(minutes)                              // 120
}
```

Pass `baseDate` to `parse(_:baseDate:)` to resolve relative dates against a fixed point in time. By default the parser uses the current date. The result keeps the calendar day and wall-clock time in separate fields. Use highlight ranges with the original input string.

## Language and date rules

- `languageCode` selects English, French, Spanish, Portuguese, German or Dutch rules. Other languages fall back to numeric times, numeric dates and priority markers.
- `locale` controls slash-date order. With `en_US`, `5/6` means May 6. With `en_GB`, it means June 5. Calendar arithmetic uses `Calendar.current`.
- English supports recurrence hints such as `every Monday`. The library returns the hint without scheduling future events.

## Limits

The rules target a single task. A time range takes precedence over a single time, and an explicit duration overrides the inferred duration. Inferred durations are capped at twelve hours. Ambiguous phrases can require review. For example, English `at 3` means 15:00, while French `5h` without context stays in the title.

## Tests

Run `swift test` from the package root with Swift 5.9 or later. The [test suite](Tests/SwiftTaskParserTests/NaturalLanguageDateParserTests.swift) covers the examples above, multilingual ambiguities, locale-dependent dates, leap days and oversized numbers.
