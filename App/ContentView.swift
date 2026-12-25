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
                    if let deadline = audio.sessionDeadline,
                       audio.state == .armed || audio.state == .recording || audio.state == .done {
                        Text("الجلسة مفعّلة حتى \(deadline, style: .time) — الإملاء من كيبورد واتساب مباشرة، بدون ما ترجع لهون.")
                            .font(.footnote).foregroundColor(.secondary)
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
                    Text("طول ما الجلسة مفعّلة رح تشوف نقطة برتقالية فوق الشاشة (مؤشر الميكروفون من آبل)، وفي استهلاك بطارية إضافي. الجلسة بتضل ٤ ساعات وبتتجدد مع كل إملاء، أو انهيها من هون وقت بدك.")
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
                    Text("التحسين في هذه النسخة قواعد محلية بسيطة، وليس نموذج ذكاء اصطناعي بعد.")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Section(header: Text("طريقة الاستخدام")) {
                    Text("1. فعّل الكيبورد من الإعدادات ← عام ← لوحة المفاتيح ← لوحات المفاتيح ← إضافة «همسة»، ثم فعّل «السماح بالوصول الكامل».")
                    Text("2. في واتساب بدّل لهذا الكيبورد. أول مرة بس اضغط 🎙️، رح يفتح هالتطبيق لحظة للتفعيل ويرجعك لواتساب لحاله.")
                    Text("3. بعدها كل شي من واتساب: اضغط 🎙️ واحكي، كلامك بيظهر بنافذة الكيبورد مباشرة، اضغط ⏹ وبينزل النص بمربع الرسالة لحاله. وزر ✨ بينظّف النص الموجود.")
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
