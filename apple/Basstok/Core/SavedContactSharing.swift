import Contacts
import Foundation

// This is a transient export of supplied saved
// details, never a lookup of a Member, verification number, source ID or photo.
enum SavedContactSharing {
    enum Field: String, Hashable, Sendable {
        case name, phoneticName, previousName, organization, phoneticOrganization
        case phones, emails, urls, postalAddresses, birthday, alternateBirthday, dates
        case socialAddresses, socialIdentifiers, instantAddresses, relations, photo
    }
    enum SharingError: Error, Equatable {
        case invalidDetails, noShareableDetails, oversizedPayload, invalidSerialization
        case unsupportedFields([Field])
    }
    struct Payload: Sendable {
        let data: Data
        let filename: String
        let omissions: [Field]
        var mediaType: String { "text/vcard" }
    }

    static func payload(details: SavedContactDetails, displayLabel: String) throws -> Payload {
        do { try details.validate() } catch { throw SharingError.invalidDetails }
        let contact = CNMutableContact()
        if let name = details.name {
            contact.namePrefix = name.prefix ?? ""; contact.givenName = name.given ?? ""
            contact.middleName = name.middle ?? ""; contact.familyName = name.family ?? ""
            contact.nameSuffix = name.suffix ?? ""; contact.nickname = name.nickname ?? ""
            contact.phoneticGivenName = name.phoneticGiven ?? ""; contact.phoneticMiddleName = name.phoneticMiddle ?? ""
            contact.phoneticFamilyName = name.phoneticFamily ?? ""; contact.previousFamilyName = name.previousFamily ?? ""
        }
        if let organization = details.organization {
            contact.organizationName = organization.name ?? ""; contact.jobTitle = organization.title ?? ""
            contact.departmentName = organization.department ?? ""; contact.phoneticOrganizationName = organization.phoneticName ?? ""
        }
        contact.phoneNumbers = (details.phones ?? []).map { .init(label: $0.label, value: CNPhoneNumber(stringValue: $0.value)) }
        contact.emailAddresses = (details.emails ?? []).map { .init(label: $0.label, value: $0.value as NSString) }
        contact.urlAddresses = (details.urls ?? []).map { .init(label: $0.label, value: $0.value as NSString) }
        contact.postalAddresses = (details.postalAddresses ?? []).map { value in
            let address = CNMutablePostalAddress()
            address.street = value.street; address.city = value.city; address.state = value.region
            address.postalCode = value.postalCode; address.country = value.country; address.isoCountryCode = value.countryCode
            address.subLocality = value.sublocality; address.subAdministrativeArea = value.subregion
            return .init(label: value.label, value: address)
        }
        if let birthday = details.birthday { contact.birthday = try components(birthday, field: .birthday) }
        if let birthday = details.alternateBirthday { contact.nonGregorianBirthday = try components(birthday, field: .alternateBirthday) }
        contact.dates = try (details.dates ?? []).map { .init(label: $0.label, value: try components($0.value, field: .dates) as NSDateComponents) }
        contact.socialProfiles = (details.socialAddresses ?? []).map {
            .init(label: $0.label, value: CNSocialProfile(urlString: $0.url, username: $0.username, userIdentifier: nil, service: $0.service))
        }
        contact.instantMessageAddresses = (details.instantAddresses ?? []).map {
            .init(label: $0.label, value: CNInstantMessageAddress(username: $0.username, service: $0.service))
        }
        contact.contactRelations = (details.relations ?? []).map { .init(label: $0.label, value: CNContactRelation(name: $0.name)) }
        let texts = [contact.namePrefix, contact.givenName, contact.middleName, contact.familyName, contact.nameSuffix,
            contact.nickname, contact.phoneticGivenName, contact.phoneticMiddleName, contact.phoneticFamilyName,
            contact.previousFamilyName, contact.organizationName, contact.jobTitle, contact.departmentName, contact.phoneticOrganizationName]
        guard texts.contains(where: { !$0.isEmpty }) || !contact.phoneNumbers.isEmpty || !contact.emailAddresses.isEmpty ||
            !contact.urlAddresses.isEmpty || !contact.postalAddresses.isEmpty || contact.birthday != nil || contact.nonGregorianBirthday != nil ||
            !contact.dates.isEmpty || !contact.socialProfiles.isEmpty || !contact.instantMessageAddresses.isEmpty || !contact.contactRelations.isEmpty else {
            throw SharingError.noShareableDetails
        }
        let data = try CNContactVCardSerialization.data(with: [contact])
        guard !data.isEmpty, data.count <= 64 * 1024 else { throw SharingError.oversizedPayload }
        let decoded = try CNContactVCardSerialization.contacts(with: data)
        guard decoded.count == 1 else { throw SharingError.invalidSerialization }
        try validateRoundTrip(details: details, contact: decoded[0])
        var omissions: [Field] = []
        if case .asset? = details.photo { omissions.append(.photo) }
        if details.socialAddresses?.contains(where: { !$0.userIdentifier.isEmpty }) == true { omissions.append(.socialIdentifiers) }
        return Payload(data: data, filename: filename(displayLabel), omissions: omissions)
    }

    // A serializer may support fewer fields than CNMutableContact itself. No
    // populated field may silently disappear, acquire a prefix or lose its label.
    static func validateRoundTrip(details: SavedContactDetails, contact: CNContact) throws {
        var lost = Set<Field>()
        func text(_ field: Field, _ key: String, _ expected: String?, _ actual: () -> String) {
            guard let expected, !expected.isEmpty else { return }
            if !contact.isKeyAvailable(key) || actual() != expected { lost.insert(field) }
        }
        func values<Value: Equatable>(_ field: Field, _ key: String, _ expected: [Value]?, _ actual: () -> [Value]) {
            guard let expected, !expected.isEmpty else { return }
            if !contact.isKeyAvailable(key) || actual() != expected { lost.insert(field) }
        }
        let name = details.name
        text(.name, CNContactNamePrefixKey, name?.prefix) { contact.namePrefix }
        text(.name, CNContactGivenNameKey, name?.given) { contact.givenName }
        text(.name, CNContactMiddleNameKey, name?.middle) { contact.middleName }
        text(.name, CNContactFamilyNameKey, name?.family) { contact.familyName }
        text(.name, CNContactNameSuffixKey, name?.suffix) { contact.nameSuffix }
        text(.name, CNContactNicknameKey, name?.nickname) { contact.nickname }
        text(.phoneticName, CNContactPhoneticGivenNameKey, name?.phoneticGiven) { contact.phoneticGivenName }
        text(.phoneticName, CNContactPhoneticMiddleNameKey, name?.phoneticMiddle) { contact.phoneticMiddleName }
        text(.phoneticName, CNContactPhoneticFamilyNameKey, name?.phoneticFamily) { contact.phoneticFamilyName }
        text(.previousName, CNContactPreviousFamilyNameKey, name?.previousFamily) { contact.previousFamilyName }
        text(.organization, CNContactOrganizationNameKey, details.organization?.name) { contact.organizationName }
        text(.organization, CNContactJobTitleKey, details.organization?.title) { contact.jobTitle }
        text(.organization, CNContactDepartmentNameKey, details.organization?.department) { contact.departmentName }
        text(.phoneticOrganization, CNContactPhoneticOrganizationNameKey, details.organization?.phoneticName) { contact.phoneticOrganizationName }
        values(.phones, CNContactPhoneNumbersKey, details.phones) {
            contact.phoneNumbers.map { SavedContactChannel(label: $0.label ?? "", value: $0.value.stringValue) }
        }
        values(.emails, CNContactEmailAddressesKey, details.emails) {
            contact.emailAddresses.map { SavedContactChannel(label: $0.label ?? "", value: $0.value as String) }
        }
        values(.urls, CNContactUrlAddressesKey, details.urls) {
            contact.urlAddresses.map { SavedContactChannel(label: $0.label ?? "", value: $0.value as String) }
        }
        values(.postalAddresses, CNContactPostalAddressesKey, details.postalAddresses) {
            contact.postalAddresses.map { .init(label: $0.label ?? "", street: $0.value.street, city: $0.value.city,
                region: $0.value.state, postalCode: $0.value.postalCode, country: $0.value.country,
                countryCode: $0.value.isoCountryCode, sublocality: $0.value.subLocality, subregion: $0.value.subAdministrativeArea) }
        }
        func date(_ field: Field, _ key: String, _ expected: SavedContactDate?, _ actual: () -> DateComponents?) throws {
            guard let expected else { return }
            guard contact.isKeyAvailable(key), let actual = actual(), matches(try components(expected, field: field), actual) else {
                lost.insert(field); return
            }
        }
        try date(.birthday, CNContactBirthdayKey, details.birthday) { contact.birthday }
        try date(.alternateBirthday, CNContactNonGregorianBirthdayKey, details.alternateBirthday) { contact.nonGregorianBirthday }
        if let dates = details.dates, !dates.isEmpty {
            if !contact.isKeyAvailable(CNContactDatesKey) || dates.count != contact.dates.count { lost.insert(.dates) }
            else {
                for (expected, actual) in zip(dates, contact.dates) {
                    let expectedDate = try components(expected.value, field: .dates)
                    if expected.label != (actual.label ?? "") || !matches(expectedDate, actual.value as DateComponents) {
                        lost.insert(.dates)
                    }
                }
            }
        }
        values(.socialAddresses, CNContactSocialProfilesKey, details.socialAddresses?.map {
            SavedContactSocialAddress(label: $0.label, service: $0.service, username: $0.username, userIdentifier: "", url: $0.url)
        }) {
            contact.socialProfiles.map { .init(label: $0.label ?? "", service: $0.value.service, username: $0.value.username,
                userIdentifier: "", url: $0.value.urlString) }
        }
        values(.instantAddresses, CNContactInstantMessageAddressesKey, details.instantAddresses) {
            contact.instantMessageAddresses.map { .init(label: $0.label ?? "", service: $0.value.service, username: $0.value.username) }
        }
        values(.relations, CNContactRelationsKey, details.relations) {
            contact.contactRelations.map { .init(label: $0.label ?? "", name: $0.value.name) }
        }
        guard lost.isEmpty else { throw SharingError.unsupportedFields(lost.sorted { $0.rawValue < $1.rawValue }) }
    }

    private static func components(_ date: SavedContactDate, field: Field) throws -> DateComponents {
        // CNContact's date properties require month/day; neither unknown parts
        // nor unsupported era/calendar facts may be filled using today's date.
        guard date.era == nil, date.month != nil, date.day != nil, date.year.map({ (1...9999).contains($0) }) ?? true else {
            throw SharingError.unsupportedFields([field])
        }
        if field == .alternateBirthday {
            guard date.calendar != .unspecified && date.calendar != .gregorian && date.calendar != .iso8601 else {
                throw SharingError.unsupportedFields([field])
            }
        } else {
            guard date.calendar == .unspecified || date.calendar == .gregorian,
                  date.leapMonth == nil, date.month.map({ (1...12).contains($0) }) == true else {
                throw SharingError.unsupportedFields([field])
            }
        }
        var value = DateComponents()
        if let calendar = calendar(date.calendar) { value.calendar = Calendar(identifier: calendar) }
        value.year = date.year; value.month = date.month; value.day = date.day; value.isLeapMonth = date.leapMonth
        return value
    }
    private static func matches(_ expected: DateComponents, _ actual: DateComponents) -> Bool {
        expected.year == actual.year && expected.month == actual.month && expected.day == actual.day &&
            (expected.isLeapMonth ?? false) == (actual.isLeapMonth ?? false) &&
            (expected.calendar?.identifier ?? .gregorian) == (actual.calendar?.identifier ?? .gregorian)
    }
    private static func calendar(_ value: ContactCalendar) -> Calendar.Identifier? {
        switch value {
        case .unspecified: nil
        case .gregorian: .gregorian
        case .buddhist: .buddhist
        case .chinese: .chinese
        case .coptic: .coptic
        case .ethiopic: .ethiopicAmeteMihret
        case .ethiopicAlem: .ethiopicAmeteAlem
        case .hebrew: .hebrew
        case .iso8601: .iso8601
        case .indian: .indian
        case .islamic: .islamic
        case .japanese: .japanese
        case .persian: .persian
        case .republicOfChina: .republicOfChina
        case .islamicCivil: .islamicCivil
        case .islamicTabular: .islamicTabular
        case .islamicUmmAlQura: .islamicUmmAlQura
        }
    }
    private static func filename(_ label: String) -> String {
        // The label affects only the suggested filename, never structured names.
        // Unsafe/overlong labels use a fixed name, not a truncated contact value.
        guard !label.isEmpty, label.utf8.count <= 180, !label.hasPrefix("."),
              !label.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || "/\\:".unicodeScalars.contains($0) }) else {
            return "Contact.vcf"
        }
        return label + ".vcf"
    }
}
