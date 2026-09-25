import XCTest
import SwiftTaskParser

final class NaturalLanguageDateParserTests: XCTestCase {

    private let calendar = Calendar.current

    /// Friday, September 25, 2026 at 10:00 local time.
    private var base: Date {
        calendar.date(from: DateComponents(year: 2026, month: 9, day: 25, hour: 10))!
    }

    private func day(_ offset: Int) -> Date {
        calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: base))!
    }

    private func parse(_ text: String, _ language: String, locale: String = "fr_FR") -> ParsedTaskInput {
        NaturalLanguageDateParser(languageCode: language, locale: Locale(identifier: locale)).parse(text, baseDate: base)
    }

    private func assertTime(_ parsed: ParsedTaskInput, _ hour: Int, _ minute: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(parsed.time?.hour, hour, file: file, line: line)
        XCTAssertEqual(parsed.time?.minute, minute, file: file, line: line)
    }

    private func assertUntouched(_ text: String, _ language: String, file: StaticString = #filePath, line: UInt = #line) {
        let parsed = parse(text, language)
        XCTAssertEqual(parsed.cleanedTitle, text, file: file, line: line)
        XCTAssertNil(parsed.date, file: file, line: line)
        XCTAssertNil(parsed.time, file: file, line: line)
        XCTAssertNil(parsed.durationMinutes, file: file, line: line)
        XCTAssertTrue(parsed.highlights.isEmpty, file: file, line: line)
    }

    // MARK: English keeps its grammar

    func testEnglishDatesAndTimes() {
        let parsed = parse("Read ch 3 tomorrow at 3pm", "en", locale: "en_US")
        XCTAssertEqual(parsed.cleanedTitle, "Read ch 3")
        XCTAssertEqual(parsed.date, day(1))
        assertTime(parsed, 15, 0)

        let range = parse("Lab 3-4pm for 30 min", "en", locale: "en_US")
        assertTime(range, 15, 0)
        XCTAssertEqual(range.endTime?.hour, 16)
        XCTAssertEqual(range.durationMinutes, 30)

        // In English, "mon" is still Monday.
        XCTAssertEqual(parse("essay mon", "en", locale: "en_US").date, day(3))
        XCTAssertEqual(parse("essay tomorrow", "en-GB", locale: "en_GB").date, day(1))
    }

    // MARK: French

    func testFrenchMonIsNotMonday() {
        assertUntouched("Réviser mon cours de maths", "fr")
        assertUntouched("Finir mon exposé", "fr")
    }

    func testFrenchClockTimesAreNotDurations() {
        let parsed = parse("Finir devoir à 15h", "fr")
        XCTAssertEqual(parsed.cleanedTitle, "Finir devoir")
        assertTime(parsed, 15, 0)
        XCTAssertNil(parsed.durationMinutes)

        let tomorrow = parse("Rendu demain à 14h", "fr")
        XCTAssertEqual(tomorrow.cleanedTitle, "Rendu")
        XCTAssertEqual(tomorrow.date, day(1))
        assertTime(tomorrow, 14, 0)

        assertTime(parse("Réunion 15h30", "fr"), 15, 30)
        assertTime(parse("RDV vers 8h30", "fr"), 8, 30)
        assertTime(parse("Appeler après-demain à midi", "fr"), 12, 0)
        XCTAssertEqual(parse("Appeler après-demain à midi", "fr").date, day(2))
    }

    func testFrenchDurationsAndAmbiguousHours() {
        XCTAssertEqual(parse("Réviser 2h", "fr").durationMinutes, 120)
        XCTAssertEqual(parse("Lire chapitre 1h30", "fr").durationMinutes, 90)
        XCTAssertEqual(parse("Projet pendant 8h", "fr").durationMinutes, 480)
        XCTAssertEqual(parse("Exercices 45 min", "fr").durationMinutes, 45)
        // 5–6 h could be either a long session or an early start: left alone.
        assertUntouched("Réviser 5h", "fr")
    }

    func testFrenchDatesAndRanges() {
        let range = parse("Cours de 14h à 16h", "fr")
        XCTAssertEqual(range.cleanedTitle, "Cours")
        assertTime(range, 14, 0)
        XCTAssertEqual(range.endTime?.hour, 16)
        XCTAssertEqual(range.durationMinutes, 120)

        let monday = parse("Devoir pour lundi", "fr")
        XCTAssertEqual(monday.cleanedTitle, "Devoir")
        XCTAssertEqual(monday.date, day(3))
        XCTAssertEqual(parse("Projet dans 3 jours", "fr").date, day(3))
        XCTAssertEqual(parse("Exposé le 15 mars", "fr").date, calendar.date(from: DateComponents(year: 2027, month: 3, day: 15)))
        // Recurring phrases aren't supported, so they stay as typed.
        assertUntouched("Sport chaque lundi", "fr")
    }

    // MARK: Spanish

    func testSpanishNumberRangesAreNotTimes() {
        assertUntouched("Leer capítulos 3 a 5", "es")
        assertUntouched("Estudiar por la mañana", "es")
        assertUntouched("Gimnasio los lunes", "es")
    }

    func testSpanishTimesAndDates() {
        let parsed = parse("Estudiar tema 5 a las 10", "es")
        XCTAssertEqual(parsed.cleanedTitle, "Estudiar tema 5")
        assertTime(parsed, 10, 0)

        let exam = parse("Examen mañana a las 3", "es")
        XCTAssertEqual(exam.cleanedTitle, "Examen")
        XCTAssertEqual(exam.date, day(1))
        assertTime(exam, 15, 0)

        let morning = parse("Clase el lunes a las 9 de la mañana", "es")
        XCTAssertEqual(morning.cleanedTitle, "Clase")
        XCTAssertEqual(morning.date, day(3))
        assertTime(morning, 9, 0)

        assertTime(parse("Llamar a las 3 y media", "es"), 15, 30)
        XCTAssertEqual(parse("Llamar pasado mañana", "es").date, day(2))
        XCTAssertEqual(parse("Repasar 2 horas", "es").durationMinutes, 120)
        XCTAssertEqual(parse("Reunión de 15:00 a 17:00", "es").endTime?.hour, 17)
    }

    // MARK: Portuguese (pt-BR)

    func testPortugueseTimesAndDates() {
        let parsed = parse("Estudar às 15h", "pt-BR")
        XCTAssertEqual(parsed.cleanedTitle, "Estudar")
        assertTime(parsed, 15, 0)
        XCTAssertNil(parsed.durationMinutes)

        let exam = parse("Prova amanhã às 9 da manhã", "pt-BR")
        XCTAssertEqual(exam.cleanedTitle, "Prova")
        XCTAssertEqual(exam.date, day(1))
        assertTime(exam, 9, 0)

        XCTAssertEqual(parse("Entregar na sexta-feira", "pt-BR").date, day(7))
        assertTime(parse("Revisar as 15h", "pt-BR"), 15, 0)
        XCTAssertEqual(parse("Trabalho em 2 dias", "pt-BR").date, day(2))
    }

    func testPortugueseAmbiguousWordsStayInTitle() {
        assertUntouched("Ler a segunda parte", "pt-BR")
        assertUntouched("Ler até 3 capítulos", "pt-BR")
        assertUntouched("Corrigir as 3 provas", "pt-BR")
    }

    // MARK: German

    func testGermanAmIsNotAMAndUhrIsATime() {
        let parsed = parse("Kapitel 5 am Montag lesen", "de")
        XCTAssertEqual(parsed.cleanedTitle, "Kapitel 5 lesen")
        XCTAssertEqual(parsed.date, day(3))
        XCTAssertNil(parsed.time)

        let tomorrow = parse("Mathe morgen um 15 Uhr", "de")
        XCTAssertEqual(tomorrow.cleanedTitle, "Mathe")
        XCTAssertEqual(tomorrow.date, day(1))
        assertTime(tomorrow, 15, 0)

        let colon = parse("Mathe lernen um 15:00", "de")
        XCTAssertEqual(colon.cleanedTitle, "Mathe lernen")
        assertTime(colon, 15, 0)

        XCTAssertEqual(parse("Mathe heute Morgen", "de").date, day(0))
        XCTAssertEqual(parse("Referat in einer Woche", "de").date, day(7))
        XCTAssertEqual(parse("2 Stunden lernen", "de").durationMinutes, 120)
        XCTAssertEqual(parse("Vorlesung von 14 bis 16 Uhr", "de").endTime?.hour, 16)
    }

    func testGermanAmbiguousPhrasesStayInTitle() {
        assertUntouched("Lernen um 3 Punkte zu holen", "de")
        assertUntouched("Kapitel 3 bis 5", "de")
        assertUntouched("Sport jeden Montag", "de")
    }

    // MARK: Dutch

    func testDutchTimesAndDurations() {
        let parsed = parse("Wiskunde om 3 uur", "nl")
        XCTAssertEqual(parsed.cleanedTitle, "Wiskunde")
        assertTime(parsed, 15, 0)

        XCTAssertEqual(parse("2 uur studeren", "nl").durationMinutes, 120)
        XCTAssertEqual(parse("Tentamen op vrijdag", "nl").date, day(7))
        XCTAssertEqual(parse("morgenochtend lezen", "nl").date, day(1))
        // "8 uur" is eight hours or eight o'clock.
        assertUntouched("8 uur studeren", "nl")
        assertUntouched("elke maandag sporten", "nl")
    }

    // MARK: Languages without tables

    func testLanguagesWithoutTablesOnlyUseNeutralRules() {
        assertUntouched("明日15時に数学", "ja")
        assertUntouched("내일 3시 수학", "ko")

        let neutral = parse("कल 3 बजे गणित 14:30 !!", "hi")
        XCTAssertEqual(neutral.cleanedTitle, "कल 3 बजे गणित")
        assertTime(neutral, 14, 30)
        XCTAssertEqual(neutral.priority, "medium")
    }

    // MARK: Slash dates follow the locale

    func testSlashDatesFollowLocaleOrder() {
        let march15 = calendar.date(from: DateComponents(year: 2027, month: 3, day: 15))
        XCTAssertEqual(parse("3/15 提出", "ja", locale: "ja_JP").date, march15)
        XCTAssertEqual(parse("5/6 제출", "ko", locale: "ko_KR").date, calendar.date(from: DateComponents(year: 2027, month: 5, day: 6)))
        XCTAssertEqual(parse("due 3/15", "en", locale: "en_US").date, march15)
        XCTAssertEqual(parse("due 15/3", "en", locale: "en_GB").date, march15)

        // Not a date in a day-first locale: kept in the title instead of silently dropped.
        let invalid = parse("due 3/15", "en", locale: "en_GB")
        XCTAssertEqual(invalid.cleanedTitle, "due 3/15")
        XCTAssertNil(invalid.date)
        assertUntouched("3/15 rendu", "fr")
    }

    // MARK: Public examples and boundaries

    func testEnglishExample() {
        let input = "Review notes tomorrow at 3pm !!"
        let task = parse(input, "en", locale: "en_US")
        XCTAssertEqual(task.cleanedTitle, "Review notes")
        XCTAssertEqual(task.date, day(1))
        assertTime(task, 15, 0)
        XCTAssertEqual(task.priority, "medium")
        XCTAssertEqual(task.highlights.map { String(input[$0.range]) }, ["tomorrow", "at 3pm", "!!"])
    }

    func testFrenchExample() {
        let input = "Préparer mon exposé demain de 14h à 16h"
        let task = parse(input, "fr")
        XCTAssertEqual(task.cleanedTitle, "Préparer mon exposé")
        XCTAssertEqual(task.date, day(1))
        assertTime(task, 14, 0)
        XCTAssertEqual(task.endTime?.hour, 16)
        XCTAssertEqual(task.durationMinutes, 120)
    }

    func testOversizedNumbersDoNotOverflow() {
        XCTAssertNil(parse("Study for \(Int.max) hours", "en").durationMinutes)
        XCTAssertNil(parse("Study for 1h \(Int.max)m", "en").durationMinutes)
        XCTAssertNil(parse("Meet in \(Int.max) weeks", "en").date)
    }

    func testISODateRequiresARealCalendarDay() {
        for language in ["en", "fr"] {
            assertUntouched("Review 2026-02-30", language)
            let leapDay = parse("Review 2028-02-29", language)
            XCTAssertEqual(leapDay.cleanedTitle, "Review")
            XCTAssertEqual(leapDay.date, calendar.date(from: DateComponents(year: 2028, month: 2, day: 29)))
        }
    }
}
