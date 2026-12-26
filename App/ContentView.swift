import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var audio: AudioSessionManager
    @State private var removeFillers = SharedStore.enhanceRemoveFillers
    @ObservedObject private var enhanceModel = EnhanceModelManager.shared

    private var versionText: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "؟"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "؟"
        return "همسة \(v) (\(b))"
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text(versionText)) {
                    Text("رقم النسخة: \(versionText)")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Section(header: Text("الحالة")) {
                    HStack {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 12, height: 12)
                        Text(statusText)
                    }
                    if let deadline = audio.sessionDeadline,
                       audio.state == .armed || audio.state == .recording || audio.state == .done {
                        Text(audio.closeAfterDictation
                             ? "الميكروفون بيشتغل بس وقت الإملاء وبيسكّر بعده لحاله."
                             : "الجلسة مفعّلة حتى \(deadline, style: .time) — الإملاء من كيبورد واتساب مباشرة، بدون ما ترجع لهون.")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    if !audio.lastReturnAttempt.isEmpty {
                        Text(audio.lastReturnAttempt).font(.footnote).foregroundColor(.secondary)
                    }
                    if let error = audio.errorMessage {
                        Text(error).foregroundColor(.red).font(.footnote)
                    }
                }
                if audio.state == .recording || audio.state == .transcribing {
                    Section(header: Text("كلامك مباشرة")) {
                        Text(audio.partialText.isEmpty ? "عم بسمعك..." : audio.partialText)
                            .font(.title3)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Section(header: Text("التحكم")) {
                    if audio.state == .recording {
                        Button("⏹ إيقاف وتحويل لنص") { audio.stopAndTranscribe() }
                    } else if audio.state == .armed || audio.state == .done {
                        Button("🎙️ ابدأ التسجيل من هون") { audio.beginRecording() }
                        Button("إنهاء الجلسة", role: .destructive) { audio.endSession() }
                    } else {
                        Button("🎙️ تفعيل الجلسة والرجوع لواتساب") {
                            audio.armSession(returnToWhatsApp: true)
                        }
                    }
                    Toggle("إغلاق الميكروفون بعد كل إملاء", isOn: $audio.closeAfterDictation)
                    Toggle("البقاء بالخلفية بدون انتقال (٣٠ دقيقة)", isOn: $audio.keepAliveEnabled)
                    Text("بعد أول تفعيل بيضل التطبيق حي بالخلفية بصوت صامت والميكروفون مسكّر (بدون نقطة برتقالية)، فالإملاء التالي بيبدأ من الكيبورد مباشرة بدون ما يفتح التطبيق. بيستهلك بطارية بسيطة، وبيتجدد مع كل إملاء وبينتهي لحاله بعد المدة.")
                        .font(.footnote).foregroundColor(.secondary)
                    Picker("الرجوع إلى", selection: $audio.returnTarget) {
                        Text("واتساب العادي").tag("regular")
                        Text("واتساب بزنس").tag("business")
                        Text("تيليغرام").tag("telegram")
                        Text("الملاحظات").tag("notes")
                    }
                    .pickerStyle(.segmented)
                    Text("آبل ما بتسمح للكيبورد يعرف من أي تطبيق إجيت، فاختر هون التطبيق اللي بترجعله بعد ومضة التفعيل، وبيرجعك لآخر محادثة مفتوحة فيه. غيّره إذا بدّلت التطبيق اللي عم تملي فيه.")
                        .font(.footnote).foregroundColor(.secondary)
                    if audio.returnTarget == "regular" {
                        Picker("طريقة فتح واتساب العادي", selection: $audio.returnMethod) {
                            Text("رابط عالمي").tag("universal")
                            Text("wa.me").tag("wame")
                            Text("مخطط واتساب").tag("scheme")
                            Text("consumer").tag("consumer")
                        }
                        Text("واتساب وواتساب بزنس بيتنازعوا على نفس الرابط، وآيفونك بيختار بزنس. جرّب الأزرار تحت واحد واحد: اللي بيفتح واتساب العادي عندك، اختر طريقته من فوق واعتمدها.")
                            .font(.footnote).foregroundColor(.secondary)
                        Button("جرّب ١: whatsapp-consumer://app (الأرجح)") { audio.testReturnURL("whatsapp-consumer://app") }
                        Button("جرّب ٢: whatsapp-consumer://") { audio.testReturnURL("whatsapp-consumer://") }
                        Button("جرّب ٣: رابط عالمي api.whatsapp.com") { audio.testReturnURL("https://api.whatsapp.com/") }
                        Button("جرّب ٤: wa.me") { audio.testReturnURL("https://wa.me/") }
                        Button("جرّب ٥: whatsapp://app") { audio.testReturnURL("whatsapp://app") }
                    }
                    Text(audio.closeAfterDictation
                         ? "كل إملاء لحاله: اضغط 🎙️ بالكيبورد، بيفتح التطبيق لحظة ويرجعك لواتساب وانت عم تسجّل، اضغط ⏹ وبينزل النص وبيسكّر الميكروفون. النقطة البرتقالية بتظهر بس وقت التسجيل."
                         : "جلسة طويلة: الميكروفون بيضل جاهز ٤ ساعات (نقطة برتقالية واستهلاك بطارية إضافي) والإملاء من الكيبورد بدون فتح التطبيق. انهي الجلسة من هون وقت بدك.")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if !audio.lastResult.isEmpty {
                    Section(header: Text("آخر نص")) {
                        Text(audio.lastResult)
                        Button("نسخ (احتياط)") {
                            UIPasteboard.general.string = audio.lastResult
                        }
                        .font(.footnote)
                    }
                }
                Section(header: Text("✨ التحسين")) {
                    Toggle("حذف كلمات الحشو (يعني، هيك...)", isOn: $removeFillers)
                        .onChange(of: removeFillers) { newValue in
                            SharedStore.enhanceRemoveFillers = newValue
                        }
                    Text("التحسين الحالي محلي وفوري: بيصلّح التصحيح الذاتي (عفواً/أقصد)، بيحذف الحشو، وبيظبط الترقيم والتنسيق والقوائم. النص ما بيطلع من جهازك أبداً.")
                        .font(.footnote).foregroundColor(.secondary)
                    if enhanceModel.isDownloaded {
                        Text("نموذج التحسين الذكي (Qwen) منزّل على الجهاز ✓ — بيشتغل بالنسخة الجاية مع محرّكه.")
                            .font(.footnote).foregroundColor(.secondary)
                        Button("حذف النموذج", role: .destructive) { enhanceModel.deleteModel() }
                    } else if enhanceModel.isDownloading {
                        ProgressView(value: enhanceModel.progress) {
                            Text("عم نزّل نموذج التحسين الذكي... \(Int(enhanceModel.progress * 100))%")
                        }
                        Button("إلغاء التنزيل") { enhanceModel.cancel() }
                    } else {
                        Button("تنزيل نموذج التحسين الذكي (حوالي 1GB، مرة وحدة)") {
                            enhanceModel.download()
                        }
                        Text("اختياري وتجهيز للنسخة الجاية: نموذج Qwen محلي بيشتغل بدون إنترنت بعد التنزيل. التحسين الحالي شغال بدونه.")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    if let e = enhanceModel.errorMessage {
                        Text(e).font(.footnote).foregroundColor(.red)
                    }
                }
                Section(header: Text("طريقة الاستخدام")) {
                    Text("1. فعّل الكيبورد من الإعدادات ← عام ← لوحة المفاتيح ← لوحات المفاتيح ← إضافة «همسة»، ثم فعّل «السماح بالوصول الكامل».")
                    Text("2. في واتساب بدّل لهذا الكيبورد واضغط 🎙️ واحكي. رح يفتح هالتطبيق لحظة ويرجعك لواتساب لحاله وانت عم تسجّل، وكلامك بيظهر بنافذة الكيبورد مباشرة.")
                    Text("3. اضغط ⏹ وبينزل النص بمربع الرسالة لحاله وبيسكّر الميكروفون. وزر ✨ بينظّف النص الموجود. إذا بدك جلسة طويلة بدون فتح التطبيق كل مرة، طفّي خيار الإغلاق بعد كل إملاء من فوق.")
                    Text("كل شيء يعمل على جهازك بدون إنترنت وبدون اشتراك.")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("همسة")
            .onAppear { audio.refreshMicPermission() }
        }
        .environment(\.layoutDirection, .rightToLeft)
    }

    private var statusText: String {
        switch audio.state {
        case .idle: return "الجلسة غير مفعّلة"
        case .armed: return "جاهز — اضغط 🎙️ من كيبورد واتساب"
        case .recording: return "عم بسجّل..."
        case .transcribing: return "عم حوّل الصوت لنص..."
        case .done: return "تم ✓"
        case .error: return "صار خطأ"
        }
    }
    private var statusColor: Color {
        switch audio.state {
        case .recording: return .red
        case .armed, .done: return .green
        case .transcribing: return .orange
        case .error: return .red
        case .idle: return .gray
        }
    }
}
