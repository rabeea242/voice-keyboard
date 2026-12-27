import Foundation
// 8 acceptance sentences (Rabee, 2026-12-27) against the deterministic
// enhance layer. The LLM layer needs the 2.1GB model on his iPhone;
// this CI test covers what can honestly run in a simulator/host.
let e = RuleBasedEnhancer(removeFillers: true)
var failures = 0
func check(_ n: Int, _ input: String, _ ok: (String) -> Bool, _ want: String) {
    let out = e.enhance(input)
    let pass = ok(out)
    print("\(pass ? "PASS" : "FAIL") \(n): \(out)  [want: \(want)]")
    if !pass { failures += 1 }
}
check(1, "يعني أنا بدي قلك إنو الموضوع، الموضوع اللي حكينا عنه مبارح، إذا فيك تبعتلي ياه اليوم قبل ما أنسى، لأنو بكرة عندي شغل كتير",
      { !$0.contains("الموضوع، الموضوع") && $0.contains("بكرة") }, "no repeat, idea kept")
check(2, "رح أروح عالمكتب أجيب كلود جديد عن الذكاء الصناعي وأقراه هالأسبوع",
      { $0.contains("مكتبة") && $0.contains("كتاب") && !$0.contains("كلود") }, "مكتبة + كتاب")
check(3, "منلتقي الساعة خمسة، عفواً أقصد الساعة ستة، عند باب الجامعة",
      { $0.contains("ستة") && !$0.contains("خمسة") && !$0.contains("أقصد") }, "ستة only")
check(4, "شو الأخبار، وينك ما عم تبين، من زمان ما حكينا",
      { $0.contains("شو الأخبار") && $0.contains("وينك") }, "dialect kept")
check(5, "بعتلك الملف على الإيميل، شيك عليه please وقلي إذا وصل",
      { $0.contains("please") && !$0.contains("بليز") }, "please stays English")
check(6, "فيك تبعتلي الصور اللي صورناها بالرحلة لما تفضى",
      { $0.hasSuffix("؟") }, "ends with ؟")
check(7, "أنا خلصت الشغل اللي طلبته مني وبعته إلك، بس في شغلة تانية بدي اسألك عنها لما تفضى، هي موضوع الاجتماع تبع بكرة",
      { $0.contains("خلصت الشغل") && $0.contains("الاجتماع") }, "both ideas kept")
check(8, "رح أتأخر شوي اليوم",
      { $0.count < 30 }, "stays short, nothing invented")
print(failures == 0 ? "ALL PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
