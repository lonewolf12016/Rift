import Foundation

struct PlaybackLanguages: Equatable, Sendable {
    static let audioKey = "riftPreferredAudioLanguage"
    static let subtitlesEnabledKey = "riftSubtitlesEnabled"
    static let subtitleKey = "riftPreferredSubtitleLanguage"
    static let system = ""

    let audio: String?
    let subtitles: String?

    init(defaults: UserDefaults = .standard) {
        let device = Locale.preferredLanguages.first ?? Locale.current.identifier
        audio = Self.code(for: defaults.string(forKey: Self.audioKey)) ?? Self.code(for: device)
        subtitles = defaults.bool(forKey: Self.subtitlesEnabledKey)
            ? Self.code(for: defaults.string(forKey: Self.subtitleKey)) ?? Self.code(for: device)
            : nil
    }

    struct Option: Identifiable {
        let id: String
        let name: String
    }

    static func options(in locale: Locale) -> [Option] {
        codes.map { code in
            Option(id: code, name: locale.localizedString(forLanguageCode: code)
                ?? Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code)
        }.sorted { $0.name.compare($1.name, options: .caseInsensitive, locale: locale) == .orderedAscending }
    }

    static func code(for value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let base = normalized.split(whereSeparator: { $0 == "-" || $0 == "_" }).first,
           let code = aliases[String(base)] { return code }
        return englishNames[normalized]
    }

    static func discLanguageCodes(for code: String?) -> [String] {
        guard let code, let row = rows.first(where: { $0.first == code }) else { return [] }
        return row.filter { $0.utf8.count == 3 }
    }

    private static let rows = iso639.split(whereSeparator: \.isWhitespace).map { $0.split(separator: "/").map(String.init) }
    private static let codes = rows.compactMap(\.first)
    private static let aliases = rows.reduce(into: ["cmn": "zh", "iw": "he", "in": "id", "ji": "yi"]) { aliases, row in
        guard let code = row.first else { return }
        for alias in row { aliases[alias] = code }
    }
    private static let englishNames = codes.reduce(into: [String: String]()) { names, code in
        if let name = Locale(identifier: "en").localizedString(forLanguageCode: code) {
            names[name.lowercased()] = code
        }
    }

    // Library of Congress ISO 639-2. Each entry starts with the preferred code followed by any aliases.
    // https://www.loc.gov/standards/iso639-2/ISO-639-2_utf-8.txt
    private static let iso639 = """
    aa/aar ab/abk ace ach ada ady afa afh af/afr ain ak/aka akk
    sq/sqi/alb ale alg alt am/amh ang anp apa ar/ara arc an/arg hy/hye/arm
    arn arp art arw as/asm ast ath aus av/ava ae/ave awa ay/aym
    az/aze bad bai ba/bak bal bm/bam ban eu/eus/baq bas bat bej be/bel
    bem bn/ben ber bho bih bik bin bi/bis bla bnt bs/bos bra
    br/bre btk bua bug bg/bul my/mya/bur byn cad cai car ca/cat cau
    ceb cel ch/cha chb ce/che chg zh/zho/chi chk chm chn cho chp
    chr cu/chu cv/chv chy cmc cnr cop kw/cor co/cos cpe cpf cpp
    cr/cre crh crp csb cus cs/ces/cze dak da/dan dar day del den
    dgr din dv/div doi dra dsb dua dum nl/nld/dut dyu dz/dzo efi
    egy eka elx en/eng enm eo/epo et/est ee/ewe ewo fan fo/fao fat
    fj/fij fil fi/fin fiu fon fr/fra/fre frm fro frr frs fy/fry ff/ful
    fur gaa gay gba gem ka/kat/geo de/deu/ger gez gil gd/gla ga/gle gl/glg
    gv/glv gmh goh gon gor got grb grc el/ell/gre gn/grn gsw gu/guj
    gwi hai ht/hat ha/hau haw he/heb hz/her hil him hi/hin hit hmn
    ho/hmo hr/hrv hsb hu/hun hup iba ig/ibo is/isl/ice io/ido ii/iii ijo iu/iku
    ie/ile ilo ia/ina inc id/ind ine inh ik/ipk ira iro it/ita jv/jav
    jbo ja/jpn jpr jrb kaa kab kac kl/kal kam kn/kan kar ks/kas
    kr/kau kaw kk/kaz kbd kha khi km/khm kho ki/kik rw/kin ky/kir kmb
    kok kv/kom kg/kon ko/kor kos kpe krc krl kro kru kj/kua kum
    ku/kur kut lad lah lam lo/lao la/lat lv/lav lez li/lim ln/lin lt/lit
    lol loz lb/ltz lua lu/lub lg/lug lui lun luo lus mk/mkd/mac mad
    mag mh/mah mai mak ml/mal man mi/mri/mao map mr/mar mas ms/msa/may mdf
    mdr men mga mic min mkh mg/mlg mt/mlt mnc mni mno moh
    mn/mon mos mun mus mwl mwr myn myv nah nai nap na/nau
    nv/nav nr/nbl nd/nde ng/ndo nds ne/nep new nia nic niu nn/nno nb/nob
    nog non no/nor nqo nso nub nwc ny/nya nym nyn nyo nzi
    oc/oci oj/oji or/ori om/orm osa os/oss ota oto paa pag pal pam
    pa/pan pap pau peo fa/fas/per phi phn pi/pli pl/pol pon pt/por pra
    pro ps/pus qu/que raj rap rar roa rm/roh rom ro/ron/rum rn/run rup
    ru/rus sad sg/sag sah sai sal sam sa/san sas sat scn sco
    sel sem sga sgn shn sid si/sin sio sit sla sk/slk/slo sl/slv
    sma se/sme smi smj smn sm/smo sms sn/sna sd/snd snk sog so/som
    son st/sot es/spa sc/srd srn sr/srp srr ssa ss/ssw suk su/sun sus
    sux sw/swa sv/swe syc syr ty/tah tai ta/tam tt/tat te/tel tem ter
    tet tg/tgk tl/tgl th/tha bo/bod/tib tig ti/tir tiv tkl tlh tli tmh
    tog to/ton tpi tsi tn/tsn ts/tso tk/tuk tum tup tr/tur tut tvl
    tw/twi tyv udm uga ug/uig uk/ukr umb ur/urd uz/uzb vai ve/ven vi/vie
    vo/vol vot wak wal war was cy/cym/wel wen wa/wln wo/wol xal xh/xho
    yao yap yi/yid yo/yor ypk zap zbl zen zgh za/zha znd zu/zul
    zun zza
    yue
    """
}
