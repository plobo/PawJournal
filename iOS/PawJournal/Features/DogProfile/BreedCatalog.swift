import Foundation

/// The searchable breed list §4.1 asks for.
///
/// Breed is stored as a plain `String` on `Dog` (and `DogContext`), not an enum: this list is a
/// convenience for typing, never a constraint. "Mixed/Unknown" is a first-class answer — most
/// rescues have no better one, and §7.3 reasons about size class and life stage, not breed, so
/// an unknown breed costs the analysis nothing.
enum BreedCatalog {
    static let mixed = "Mixed/Unknown"

    /// Deliberately not exhaustive — the FCI recognizes ~350. This covers the common cases and
    /// the free-text field covers the rest.
    static let all: [String] = [
        mixed,
        "Affenpinscher",
        "Afghan Hound",
        "Airedale Terrier",
        "Akita",
        "Alaskan Malamute",
        "American Bulldog",
        "American Pit Bull Terrier",
        "American Staffordshire Terrier",
        "Australian Cattle Dog",
        "Australian Shepherd",
        "Basenji",
        "Basset Hound",
        "Beagle",
        "Bearded Collie",
        "Bernese Mountain Dog",
        "Bichon Frise",
        "Bloodhound",
        "Border Collie",
        "Border Terrier",
        "Borzoi",
        "Boston Terrier",
        "Boxer",
        "Brittany",
        "Bull Terrier",
        "Bulldog",
        "Bullmastiff",
        "Cairn Terrier",
        "Cane Corso",
        "Cavalier King Charles Spaniel",
        "Chesapeake Bay Retriever",
        "Chihuahua",
        "Chinese Crested",
        "Chow Chow",
        "Cocker Spaniel",
        "Collie",
        "Corgi (Cardigan Welsh)",
        "Corgi (Pembroke Welsh)",
        "Dachshund",
        "Dalmatian",
        "Doberman Pinscher",
        "English Setter",
        "English Springer Spaniel",
        "Field Spaniel",
        "Finnish Lapphund",
        "Flat-Coated Retriever",
        "French Bulldog",
        "German Shepherd",
        "German Shorthaired Pointer",
        "Giant Schnauzer",
        "Golden Retriever",
        "Gordon Setter",
        "Great Dane",
        "Great Pyrenees",
        "Greater Swiss Mountain Dog",
        "Greyhound",
        "Havanese",
        "Irish Setter",
        "Irish Wolfhound",
        "Italian Greyhound",
        "Jack Russell Terrier",
        "Japanese Spitz",
        "Keeshond",
        "Kerry Blue Terrier",
        "Labrador Retriever",
        "Lagotto Romagnolo",
        "Leonberger",
        "Lhasa Apso",
        "Maltese",
        "Mastiff",
        "Miniature Pinscher",
        "Miniature Schnauzer",
        "Newfoundland",
        "Norfolk Terrier",
        "Norwegian Elkhound",
        "Nova Scotia Duck Tolling Retriever",
        "Old English Sheepdog",
        "Papillon",
        "Pekingese",
        "Pomeranian",
        "Poodle (Miniature)",
        "Poodle (Standard)",
        "Poodle (Toy)",
        "Portuguese Water Dog",
        "Pug",
        "Rhodesian Ridgeback",
        "Rottweiler",
        "Saint Bernard",
        "Saluki",
        "Samoyed",
        "Schipperke",
        "Scottish Terrier",
        "Shar Pei",
        "Shetland Sheepdog",
        "Shiba Inu",
        "Shih Tzu",
        "Siberian Husky",
        "Silky Terrier",
        "Staffordshire Bull Terrier",
        "Standard Schnauzer",
        "Tibetan Terrier",
        "Vizsla",
        "Weimaraner",
        "Welsh Terrier",
        "West Highland White Terrier",
        "Whippet",
        "Wire Fox Terrier",
        "Yorkshire Terrier"
    ]

    /// Diacritic- and case-insensitive prefix-first matching, so "shep" surfaces
    /// "German Shepherd" and typing an accent-free name still finds it.
    static func search(_ query: String) -> [String] {
        let needle = query.trimmed
        guard !needle.isEmpty else { return all }

        let matches = all.filter {
            $0.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        // A breed whose name *starts* with the query is almost always the one being typed;
        // "Terrier" shouldn't bury "Terrier"-prefixed breeds under every compound name.
        return matches.sorted { lhs, rhs in
            let lhsPrefix = lhs.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil
            let rhsPrefix = rhs.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil
            if lhsPrefix != rhsPrefix { return lhsPrefix }
            return lhs < rhs
        }
    }
}
