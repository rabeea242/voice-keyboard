import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var audio: AudioSessionManager
    @State private var removeFillers = SharedStore.enhanceRemoveFillers

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("الحالة")) {
                    HStack {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 12, height: 12)
                        Text(statusText)
                    }
                    if let error = audio.errorMessage {
                        Text(error).foregroundColor(.red).font(.footnote)
                    }
                }
                Section(header: Text("التحكم")) {
                    if audio.state == .recording {
                        Button("⏹ إيقاف وتحويل لنص") { audio.stopAndTranscribe() }
                    } else if audio.state == .armed || audio.state == .done {
                        Button("🎙️ ابدأ التسجيل") { audio.beginRecording() }
                        Button("إنهاء الجلسة", role: .destructive) { audio.endSession() }
                    } else {
                        Button("🎙️ تفعيل جلسة الإملاء") {
                            audio.armSession(recordImmediately: false)
                        }
                    }
                    Button("فتح واتساب") {
                        if let url = URL(string: "whatsapp://") {
                            UIApplication.shared.open(url)
                        }
                    }
                }
                if !audio.lastResult.isEmpty {
                    Section(header: Text("آخر نص")) {
                        Text(audio.lastResult)
                        Button("نسخ") {
                            UIPasteboard.general.string = audio.lastResult
                        }
                    }
                }
                Section(header: Text("✨ التحسين")) {
                    Toggle("حذف كلمات الحشو (يعني، هيك...)", isOn: $removeFillers)
                        .onChange(of: removeFillers) { newValue in
                            SharedStore.enhanceRemoveFillers = newValue
                        }
                    Text("التحسين في هذه النسخة قواعد محلية بسيطة، وليس نموذج ذكاء اصطناعي بعد.")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Section(header: Text("طريقة الاستخدام")) {
                    Text("1. فعّل الكيبورد من الإعدادات ← عام ← لوحة المفاتيح ← لوحات المفاتيح ← إضافة «كيبورد الصوت»، ثم فعّل «السماح بالوصول الكامل».")
                    Text("2. في واتساب بدّل لهذا الكيبورد واضغط 🎙️. أول مرة سيفتح هذا التطبيق ويبدأ التسجيل، ارجع لواتساب وتكلم، ثم اضغط 🎙️ مرة ثانية للإيقاف وسيظهر النص في مربع الكتابة.")
                    Text("3. زر ✨ ينظّف النص الموجود قبل المؤشر.")
                    Text("كل شيء يعمل على جهازك بدون إنترنت وبدون اشتراك.")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("كيبورد الصوت")
            .onAppear { audio.refreshMicPermission() }
        }
        .environment(\.layoutDirection, .rightToLeft)
    }

    private var statusText: String {
        switch audio.state {
        case .idle: return "الجلسة غير مفعّلة"
        case .armed: return "جاهز — اضغط 🎙️ من الكيبورد"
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
