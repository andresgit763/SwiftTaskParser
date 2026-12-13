# SwiftTaskParser

SwiftTaskParser uses Foundation to extract dates, times, durations and priorities from task titles.

In English, the parser reads `mon` in `essay mon` as Monday. In French, `mon` means “my” and stays in the title.

![Préparer mon exposé stays in the title. The parser reads demain as tomorrow and de 14h à 16h as a two-hour time range.](parse.svg)

## Usage

Add the package in Xcode and link `SwiftTaskParser` to your target. The package supports iOS 15+ and macOS 12+ with Swift 5.9 or later.

```swift
import Foundation
import SwiftTaskParser

let parser = NaturalLanguageDateParser(languageCode: "fr")
let text = "Préparer mon exposé demain de 14h à 16h"
let task = parser.parse(text)

print(task.cleanedTitle)                       // Préparer mon exposé
if let minutes = task.durationMinutes {
    print(minutes)                             // 120
}

print(task.highlights.map { String(text[$0.range]) })
// ["demain", "de 14h à 16h"]
```

The parser returns the date and time separately. Each highlight points into the original string, so an editor can underline the matches as you type.

## Examples

| Language | Input | Title | Schedule |
| --- | --- | --- | --- |
| EN | `Review notes tomorrow at 3pm !!` | Review notes | Tomorrow at 15:00, medium priority |
| FR | `Préparer mon exposé demain de 14h à 16h` | Préparer mon exposé | Tomorrow, 14:00–16:00 |
| ES | `Examen mañana a las 3` | Examen | Tomorrow at 15:00 |
| PT | `Prova amanhã às 9 da manhã` | Prova | Tomorrow at 09:00 |
| DE | `Mathe morgen um 15 Uhr` | Mathe | Tomorrow at 15:00 |
| NL | `Wiskunde om 3 uur` | Wiskunde | 15:00 |

## Parsing rules

- `languageCode` selects the [parsing rules](Sources/SwiftTaskParser/NaturalLanguageDateParser.swift). Other languages fall back to numeric dates, times and priority markers.
- `locale` sets the date order. The parser reads `5/6` as May 6 with `en_US` and June 5 with `en_GB`.
- The parser resolves relative dates from today using `Calendar.current`. Pass `baseDate` to `parse(_:baseDate:)` to use a fixed date.
- An explicit duration takes precedence over a time range. For `Lab 3-4pm for 30 min`, the end time is 16:00 and the duration is 30 minutes. Inferred durations are capped at 12 hours.
- In English, `every Monday` sets the `recurrence` field.
- In French, `Réviser à 5h` gives a start time of 17:00. The parser leaves `Réviser 5h` intact.

Run the [tests](Tests/SwiftTaskParserTests/NaturalLanguageDateParserTests.swift) with `swift test`.
