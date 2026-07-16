import Foundation
import SwiftData
import Testing

@testable import PawJournal

@Suite("Life stage derivation")
struct LifeStageTests {

    @Test("Small breeds become senior at 7 years, large breeds at 6")
    func largeBreedSeniorAdjustment() {
        // 78 months = 6.5y — senior for a large breed, still adult for a small one (spec §4.1).
        #expect(LifeStage.derive(ageMonths: 78, sizeClass: .large) == .senior)
        #expect(LifeStage.derive(ageMonths: 78, sizeClass: .giant) == .senior)
        #expect(LifeStage.derive(ageMonths: 78, sizeClass: .small) == .adult)
        #expect(LifeStage.derive(ageMonths: 78, sizeClass: .medium) == .adult)
    }

    @Test(
        "Age boundaries",
        arguments: [
            (0, LifeStage.puppy), (5, .puppy), (6, .adolescent), (11, .adolescent),
            (12, .adult), (83, .adult), (84, .senior), (200, .senior),
        ]
    )
    func boundaries(ageMonths: Int, expected: LifeStage) {
        #expect(LifeStage.derive(ageMonths: ageMonths, sizeClass: .medium) == expected)
    }

    @Test("The under-4-month puppy red flag window resolves to .puppy")
    func youngPuppyIsPuppyForEverySize() {
        // §7.9 red-flags "puppy under 4 months"; that must hold for a Great Dane pup too.
        for size in SizeClass.allCases {
            #expect(LifeStage.derive(ageMonths: 3, sizeClass: size) == .puppy)
        }
    }
}

@Suite("Size class suggestion")
struct SizeClassTests {

    @Test(
        "Weight maps to the spec's size bands",
        arguments: [
            (2.0, SizeClass.toy), (4.9, .toy), (5.0, .small), (9.9, .small),
            (10.0, .medium), (24.9, .medium), (25.0, .large), (44.9, .large),
            (45.0, .giant), (70.0, .giant),
        ]
    )
    func suggestion(weightKg: Double, expected: SizeClass) {
        #expect(SizeClass.suggested(forWeightKg: weightKg) == expected)
    }
}

@Suite("Urgency")
struct UrgencyTests {

    @Test("Escalation raises one level and saturates at vetNow")
    func escalation() {
        #expect(Urgency.monitor.escalated() == .vetSoon)
        #expect(Urgency.vetSoon.escalated() == .vetNow)
        #expect(Urgency.vetNow.escalated() == .vetNow)
        #expect(Urgency.monitor.escalated(by: 2) == .vetNow)
        #expect(Urgency.monitor.escalated(by: 99) == .vetNow)
    }

    @Test("Ordering lets the rules engine take the max urgency")
    func ordering() {
        #expect(Urgency.monitor < Urgency.vetSoon)
        #expect(Urgency.vetSoon < Urgency.vetNow)
        #expect([Urgency.monitor, .vetNow, .vetSoon].max() == .vetNow)
    }
}

@Suite("EntryDetails round-trip")
struct EntryDetailsTests {

    @Test("Every case survives an encode/decode round trip")
    func roundTrip() throws {
        let cases: [EntryDetails] = [
            .meal(.init(foodName: "Kibble", amount: .grams(250), finished: .some)),
            .meal(.init(foodName: "Wet", amount: .cups(1.5), finished: .all)),
            .walk(.init(durationMinutes: 30, distanceKm: 2.4, energyLevel: 4)),
            .poop(.init(consistency: 5, color: .normalBrown, contents: [.mucus, .blood])),
            .vomit(.init(appearance: .yellowBile, timesInLast24h: 3)),
            .medication(.init(name: "Apoquel", dose: "16 mg", given: true)),
            .weight(.init(kilograms: 12.4)),
            .behavior(.init(tags: [.limping, .lethargy])),
        ]

        for original in cases {
            let data = try JSONEncoder.pawJournal.encode(original)
            let decoded = try JSONDecoder.pawJournal.decode(EntryDetails.self, from: data)
            #expect(decoded == original)
        }
    }

    @Test("The persisted JSON carries an explicit kind discriminator")
    func discriminatorIsStable() throws {
        // This payload is on disk. If the shape changes, existing entries stop decoding.
        let data = try JSONEncoder.pawJournal.encode(EntryDetails.weight(.init(kilograms: 10)))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["kind"] as? String == "weight")
        #expect(json["payload"] != nil)
    }

    @Test("Out-of-range scores are clamped to the Purina scale")
    func consistencyClamping() {
        #expect(EntryDetails.Poop(consistency: 99).consistency == 7)
        #expect(EntryDetails.Poop(consistency: 0).consistency == 1)
        #expect(EntryDetails.Walk(energyLevel: 9).energyLevel == 5)
    }

    @Test("Purina 5 and above counts as loose")
    func looseThreshold() {
        #expect(EntryDetails.Poop(consistency: 4).isLoose == false)
        #expect(EntryDetails.Poop(consistency: 5).isLoose)
        #expect(EntryDetails.Poop(consistency: 7).isLoose)
    }
}
