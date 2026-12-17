import Foundation

/// A product named by a file, independent of whether it is installed locally.
/// The icon ID identifies the product, not the person who created the file.
public struct SoftwareBrand: Hashable, Sendable {
    public let iconID: String
    public let bundleIDs: [String]

    /// Only explicit authoring / processing fields may supply a product name.
    /// In particular, XMP Creator and the Producer of a music track can be people.
    public static func accepts(_ field: FieldID) -> Bool {
        switch field.name {
        case "Creator": field.group == "PDF"
        case "Producer": field.group == "PDF" || field.group == "XMP-pdf"
        case "Software", "CreatorTool", "Application", "Generator", "MetaGenerator", "Encoder",
             "Identification", "HistorySoftwareAgent", "WritingApp", "MuxingApp", "EncodingTool":
            true
        default: false
        }
    }

    /// Prefer the longest complete product name at the start. Lookups on visible
    /// rows are bounded independently of the number of supported applications.
    public static func identify(_ value: String) -> Self? {
        guard value.utf8.count <= Brands.maxNameBytes else { return nil }
        let words = tokens(in: value)
        guard let first = words.first else { return nil }
        if ["macos", "os", "mac", "ios", "ipados"].contains(first),
           words.suffix(2).elementsEqual(["quartz", "pdfcontext"]) {
            return index["quartz pdfcontext"]
        }
        var key = ""
        var result: Self?
        for (offset, word) in words.prefix(maxWords).enumerated() {
            if !key.isEmpty { key += " " }
            key += word
            guard let brand = index[key] else { continue }
            if offset == 0, ambiguous.contains(first), let next = words.dropFirst().first,
               next.first?.isNumber != true, next != "v",
               !(next.first == "v" && next.dropFirst().first?.isNumber == true) {
                continue
            }
            result = brand
        }
        return result
    }

    private static func tokens(in value: String) -> [String] {
        value.prefix(256).lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static let ambiguous: Set<String> = [
        "pages", "numbers", "photos", "word", "preview", "sketch", "aperture", "cursor",
        "keynote", "claude", "codex", "zoom", "opera", "qq", "照片", "预览", "預覽",
    ]

    struct Entry: Sendable {
        let product: SoftwareBrand
        let aliases: [String]

        init(_ icon: String, _ aliases: [String], _ bundleIDs: String...) {
            self.product = SoftwareBrand(iconID: icon, bundleIDs: bundleIDs)
            self.aliases = aliases
        }
    }

    private static let index: [String: SoftwareBrand] = {
        var result: [String: SoftwareBrand] = [:]
        for entry in entries {
            for alias in entry.aliases {
                result[tokens(in: alias).joined(separator: " ")] = entry.product
            }
        }
        return result
    }()
    private static let maxWords = index.keys.lazy.map { $0.split(separator: " ").count }.max() ?? 1
    static let entries = [
        // Documents and publishing
        Entry("pages", ["Pages", "Apple Pages", "iWork Pages", "Pages 文稿", "Pages Creator Studio"], "com.apple.Pages", "com.apple.iWork.Pages"),
        Entry("numbers", ["Numbers", "Apple Numbers", "iWork Numbers", "Numbers 表格", "Numbers Creator Studio"], "com.apple.Numbers", "com.apple.iWork.Numbers"),
        Entry("keynote", ["Keynote", "Apple Keynote", "iWork Keynote", "Keynote 演讲", "Keynote 讲演", "Keynote 講演", "Keynote Creator Studio"], "com.apple.Keynote", "com.apple.iWork.Keynote"),
        Entry("preview", ["Preview", "Apple Preview", "预览", "預覽"], "com.apple.Preview"),
        Entry("textedit", ["TextEdit", "Apple TextEdit", "文本编辑", "文字編輯"], "com.apple.TextEdit"),
        Entry("word", ["Word", "Microsoft Word", "Microsoft Office Word", "Microsoft Macintosh Word", "Microsoft Mac Word", "Microsoft Office Macintosh Word", "MS Word"], "com.microsoft.Word"),
        Entry("excel", ["Excel", "Microsoft Excel", "Microsoft Office Excel", "Microsoft Macintosh Excel", "Microsoft Mac Excel", "MS Excel"], "com.microsoft.Excel"),
        Entry("powerpoint", ["PowerPoint", "Microsoft PowerPoint", "Microsoft Office PowerPoint", "Microsoft Office Macintosh PowerPoint", "Microsoft Macintosh PowerPoint", "Microsoft Mac PowerPoint", "MS PowerPoint"], "com.microsoft.Powerpoint"),
        Entry("outlook", ["Outlook", "Microsoft Outlook", "Microsoft Office Outlook"], "com.microsoft.Outlook"),
        Entry("onenote", ["OneNote", "Microsoft OneNote"], "com.microsoft.onenote.mac"),
        Entry("wps", ["WPS", "Kingsoft WPS", "金山文档", "金山办公", "WPS文字", "WPS表格", "WPS演示"], "com.kingsoft.wpsoffice.mac", "com.kingsoft.wpsoffice.mac.global"),
        Entry("libreoffice", ["LibreOffice", "LibreOfficeDev"], "org.libreoffice.script"),
        Entry("openoffice", ["Apache OpenOffice", "OpenOffice", "OpenOffice.org"], "org.openoffice.script"),
        Entry("onlyoffice", ["ONLYOFFICE", "Ascensio System SIA ONLYOFFICE"], "asc.onlyoffice.ONLYOFFICE"),
        Entry("googledocs", ["Google Docs", "Google Documents", "Google 文档", "Google 文件"]),
        Entry("googlesheets", ["Google Sheets", "Google Spreadsheets", "Google 表格", "Google 試算表"]),
        Entry("googleslides", ["Google Slides", "Google Presentations", "Google 幻灯片", "Google 簡報"]),
        Entry("notion", ["Notion", "Notion Labs"], "notion.id"),
        Entry("obsidian", ["Obsidian"], "md.obsidian"),
        Entry("zotero", ["Zotero"], "org.zotero.zotero"),
        Entry("latex", ["LaTeX", "TeX", "pdfTeX", "XeTeX", "XeLaTeX", "LuaTeX", "LuaLaTeX", "LuaHBTeX", "TeXShop", "pdfLaTeX"]),
        Entry("overleaf", ["Overleaf"]),
        Entry("pandoc", ["Pandoc"]),
        Entry("acrobat", ["Adobe Acrobat", "Acrobat", "Adobe PDF", "Adobe PDF Library", "Adobe PDFL", "Adobe Reader"], "com.adobe.Acrobat.Pro", "com.adobe.Reader"),
        Entry("distiller", ["Acrobat Distiller", "Adobe Acrobat Distiller", "Distiller"], "com.adobe.distiller"),
        Entry("pdfexpert", ["PDF Expert", "Readdle PDF Expert"], "com.readdle.PDFExpert-Mac"),
        Entry("foxit", ["Foxit", "福昕PDF"]),
        Entry("quartz", ["Quartz PDFContext", "Quartz PDF"]),
        Entry("skia", ["Skia PDF"]),
        Entry("pdfbox", ["Apache PDFBox", "PDFBox"]),
        Entry("itext", ["iText", "itextpdf", "itextsharp"]),
        Entry("reportlab", ["ReportLab"]),
        Entry("ghostscript", ["Ghostscript", "GPL Ghostscript", "AGPL Ghostscript", "AFPL Ghostscript"]),
        Entry("wkhtmltopdf", ["wkhtmltopdf", "wkhtmltox"]),

        // Assistants and development tools
        Entry("claude", ["Claude", "Anthropic Claude", "Claude Desktop", "Claude Code", "Claude Cowork", "Anthropic Claude Code"], "com.anthropic.claudefordesktop"),
        Entry("anthropic", ["Anthropic"]),
        Entry("codex", ["Codex", "OpenAI Codex", "ChatGPT Codex", "Codex CLI", "OpenAI Codex CLI"], "com.openai.codex"),
        Entry("chatgpt", ["ChatGPT", "Chat GPT", "OpenAI ChatGPT"], "com.openai.chat", "com.openai.codex"),
        Entry("openai", ["OpenAI"]),
        Entry("googlegemini", ["Gemini", "Google Gemini", "Gemini CLI"], "com.google.GeminiMacOS"),
        Entry("deepseek", ["DeepSeek", "深度求索"]),
        Entry("kimi", ["Kimi", "Moonshot Kimi", "Kimi Code"], "com.moonshot.kimichat"),
        Entry("perplexity", ["Perplexity", "Perplexity AI"], "ai.perplexity.mac"),
        Entry("mistralai", ["Mistral AI", "Le Chat Mistral"]),
        Entry("ollama", ["Ollama"], "com.electron.ollama"),
        Entry("lmstudio", ["LM Studio", "LMStudio"], "com.lmstudio.app"),
        Entry("copilot", ["GitHub Copilot", "Microsoft Copilot", "Copilot"]),
        Entry("cursor", ["Cursor", "Cursor IDE"], "com.todesktop.230313mzl4w4u92"),
        Entry("opencode", ["OpenCode"], "ai.opencode.desktop"),
        Entry("windsurf", ["Windsurf", "Codeium Windsurf"], "com.exafunction.windsurf"),
        Entry("antigravity", ["Antigravity", "Google Antigravity"], "com.google.antigravity"),
        Entry("zcode", ["ZCode"], "dev.zcode.app"),
        Entry("vscode", ["Visual Studio Code", "VS Code", "VSCode", "Microsoft Visual Studio Code"], "com.microsoft.VSCode"),
        Entry("xcode", ["Xcode", "Apple Xcode"], "com.apple.dt.Xcode"),
        Entry("python", ["Python", "CPython"]),
        Entry("jupyter", ["Jupyter", "JupyterLab", "Jupyter Notebook"]),

        // Photo, design and visual effects
        Entry("photos", ["Photos", "Apple Photos", "照片", "Apple 照片"], "com.apple.Photos"),
        Entry("iphoto", ["iPhoto", "Apple iPhoto"], "com.apple.iPhoto"),
        Entry("aperture", ["Apple Aperture", "Aperture"], "com.apple.Aperture"),
        Entry("googlephotos", ["Google Photos", "Google 相册", "Google 相簿"]),
        Entry("lightroom-classic", ["Lightroom Classic", "Adobe Lightroom Classic", "Adobe Photoshop Lightroom Classic"], "com.adobe.Lightroom"),
        Entry("lightroom", ["Lightroom", "Adobe Lightroom", "Adobe Photoshop Lightroom", "Photoshop Lightroom"], "com.adobe.lightroomCC", "com.adobe.Lightroom"),
        Entry("photoshop", ["Photoshop", "Adobe Photoshop", "Adobe PhotoShop Elements"], "com.adobe.Photoshop"),
        Entry("camera-raw", ["Adobe Camera Raw", "Camera Raw", "Adobe Photoshop Camera Raw"]),
        Entry("illustrator", ["Illustrator", "Adobe Illustrator"], "com.adobe.illustrator"),
        Entry("indesign", ["InDesign", "Adobe InDesign"], "com.adobe.InDesign"),
        Entry("bridge", ["Adobe Bridge"], "com.adobe.bridge"),
        Entry("xd", ["Adobe XD"], "com.adobe.xd"),
        Entry("firefly", ["Adobe Firefly"]),
        Entry("affinityphoto", ["Affinity Photo", "Serif Affinity Photo"], "com.seriflabs.affinityphoto2", "com.seriflabs.affinityphoto"),
        Entry("affinitydesigner", ["Affinity Designer", "Serif Affinity Designer"], "com.seriflabs.affinitydesigner2", "com.seriflabs.affinitydesigner"),
        Entry("affinitypublisher", ["Affinity Publisher", "Serif Affinity Publisher"], "com.seriflabs.affinitypublisher2", "com.seriflabs.affinitypublisher"),
        Entry("pixelmator", ["Pixelmator", "Apple Pixelmator", "Pixelmator Pro"], "com.apple.pixelmator", "com.pixelmatorteam.pixelmator.x"),
        Entry("photomator", ["Photomator"], "com.pixelmatorteam.pixelmator.photos"),
        Entry("captureone", ["Capture One", "CaptureOne", "Phase One Capture One"], "com.captureone.captureone16", "com.phaseone.captureone15"),
        Entry("darktable", ["darktable"], "org.darktable.darktable"),
        Entry("snapseed", ["Snapseed", "Google Snapseed"]),
        Entry("dxo", ["DxO", "DxO PhotoLab", "DxO PureRAW"]),
        Entry("vsco", ["VSCO"]),
        Entry("canva", ["Canva"], "com.canva.canvaeditor"),
        Entry("figma", ["Figma"], "com.figma.Desktop"),
        Entry("sketch", ["Sketch", "Bohemian Coding Sketch"], "com.bohemiancoding.sketch3"),
        Entry("procreate", ["Procreate", "Savage Procreate"]),
        Entry("gimp", ["GIMP", "GNU Image Manipulation Program"], "org.gimp.gimp-3.0", "org.gimp.gimp-2.10"),
        Entry("inkscape", ["Inkscape"], "org.inkscape.Inkscape"),
        Entry("krita", ["Krita"], "org.kde.krita"),
        Entry("coreldraw", ["CorelDRAW", "Corel Draw"]),
        Entry("imagej", ["ImageJ", "Fiji ImageJ"]),
        Entry("imagemagick", ["ImageMagick"]),
        Entry("blender", ["Blender", "Blender Foundation"], "org.blenderfoundation.blender"),
        Entry("houdini", ["Houdini", "SideFX Houdini"]),
        Entry("autodesk", ["Autodesk", "AutoCAD", "3ds Max", "Autodesk Maya"]),
        Entry("unity", ["Unity Editor", "Unity Technologies"]),
        Entry("unrealengine", ["Unreal Engine", "Epic Games Unreal Engine"]),
        Entry("midjourney", ["Midjourney"]),
        Entry("comfyui", ["ComfyUI"]),
        Entry("stable-diffusion", ["Stable Diffusion", "StableDiffusion", "AUTOMATIC1111"]),
        Entry("dalle", ["DALL E", "OpenAI DALL E"]),

        // Sound and picture
        Entry("finalcut", ["Final Cut", "Final Cut Pro", "Apple Final Cut", "Apple Final Cut Pro", "FinalCutPro"], "com.apple.FinalCutApp", "com.apple.FinalCut"),
        Entry("logic", ["Logic Pro", "LogicPro", "Apple Logic Pro"], "com.apple.mobilelogic", "com.apple.logic10"),
        Entry("motion", ["Apple Motion"], "com.apple.Motion"),
        Entry("compressor", ["Apple Compressor"], "com.apple.Compressor"),
        Entry("quicktime", ["QuickTime", "Apple QuickTime", "QuickTime Player"], "com.apple.QuickTimePlayerX"),
        Entry("imovie", ["iMovie", "Apple iMovie"], "com.apple.iMovieApp"),
        Entry("garageband", ["GarageBand", "Apple GarageBand"], "com.apple.garageband10"),
        Entry("applemusic", ["Apple Music", "Apple iTunes", "iTunes", "Music.app"], "com.apple.Music"),
        Entry("premiere", ["Adobe Premiere", "Premiere Pro", "Adobe Premiere Pro"], "com.adobe.PremierePro"),
        Entry("aftereffects", ["After Effects", "Adobe After Effects"], "com.adobe.AfterEffects"),
        Entry("audition", ["Adobe Audition"], "com.adobe.Audition"),
        Entry("mediaencoder", ["Adobe Media Encoder", "Adobe MediaEncoder"], "com.adobe.ame.application"),
        Entry("davinciresolve", ["DaVinci Resolve", "Blackmagic Design DaVinci Resolve", "DaVinciResolve"], "com.blackmagic-design.DaVinciResolve", "com.blackmagic-design.DaVinciResolveLite"),
        Entry("capcut", ["CapCut", "剪映", "剪映专业版", "Jianying", "JianyingPro"], "com.lemon.lvoverseas", "com.lemon.lvpro"),
        Entry("obsstudio", ["OBS", "OBS Studio", "Open Broadcaster Software"], "com.obsproject.obs-studio"),
        Entry("kdenlive", ["Kdenlive"]),
        Entry("vlcmediaplayer", ["VLC", "VideoLAN VLC"], "org.videolan.vlc"),
        Entry("ffmpeg", ["FFmpeg", "FFmpeg muxer"]),
        Entry("handbrake", ["HandBrake"], "fr.handbrake.HandBrake"),
        Entry("lame", ["LAME", "LAME3"]),
        Entry("audacity", ["Audacity"], "org.audacityteam.audacity"),
        Entry("ableton", ["Ableton Live", "Ableton"], "com.ableton.live"),
        Entry("protools", ["Avid Pro Tools", "Pro Tools"]),
        Entry("reaper", ["REAPER", "Cockos REAPER"]),
        Entry("spotify", ["Spotify"], "com.spotify.client"),
        Entry("neteasecloudmusic", ["NetEase Cloud Music", "网易云音乐", "網易雲音樂"], "com.netease.163music"),

        // Browsers and sharing
        Entry("googlechrome", ["Chrome", "Google Chrome", "HeadlessChrome"], "com.google.Chrome"),
        Entry("safari", ["Safari", "Apple Safari"], "com.apple.Safari"),
        Entry("firefoxbrowser", ["Firefox", "Mozilla Firefox"], "org.mozilla.firefox"),
        Entry("edge", ["Microsoft Edge"], "com.microsoft.edgemac"),
        Entry("brave", ["Brave Browser", "BraveSoftware"], "com.brave.Browser"),
        Entry("opera", ["Opera", "Opera Browser"], "com.operasoftware.Opera"),
        Entry("wechat", ["WeChat", "Weixin", "微信"], "com.tencent.xinWeChat"),
        Entry("qq", ["Tencent QQ", "QQ"], "com.tencent.qq"),
        Entry("telegram", ["Telegram", "Telegram Desktop"], "ru.keepcoder.Telegram", "org.telegram.desktop"),
        Entry("whatsapp", ["WhatsApp"], "net.whatsapp.WhatsApp"),
        Entry("instagram", ["Instagram"]),
        Entry("tiktok", ["TikTok", "Douyin", "抖音"]),
        Entry("discord", ["Discord"], "com.hnc.Discord"),
        Entry("signal", ["Signal Messenger", "Signal Desktop"]),
        Entry("youtube", ["YouTube"]),
        Entry("zoom", ["Zoom.us", "Zoom Video Communications", "Zoom Workplace"], "us.zoom.xos"),
    ]
}
