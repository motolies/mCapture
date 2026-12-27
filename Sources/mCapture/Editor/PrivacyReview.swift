import MCaptureCore
import SwiftUI

/// 인식한 문서와 후보를 함께 보관해 편집 도중 이전 위치를 적용하지 않도록 한다.
struct PrivacyReview: Identifiable {
    let id = UUID()
    let image: CGImage
    let snapshot: EditState
    let candidates: [PrivacyCandidate]
}

struct PrivacyReviewView: View {
    let review: PrivacyReview
    let apply: ([PrivacyCandidate]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var excluded = Set<Int>()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("개인정보 가리기").font(.title2.bold())
            Text("인식에서 빠진 항목이 있을 수 있습니다. 빨간 영역을 불투명한 검정으로 가린 뒤 결과를 확인하세요.")
                .foregroundStyle(.secondary)
            HStack(spacing: 16) {
                Image(decorative: review.image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .overlay {
                        GeometryReader { geometry in
                            let factor = geometry.size.width / CGFloat(review.image.width)
                            ForEach(review.candidates.indices, id: \.self) { index in
                                if !excluded.contains(index) {
                                    let box = review.candidates[index].bounds
                                    Rectangle()
                                        .fill(.red.opacity(0.3))
                                        .border(.red)
                                        .frame(width: box.width * factor, height: box.height * factor)
                                        .position(x: box.midX * factor, y: box.midY * factor)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                List(review.candidates.indices, id: \.self) { index in
                    let item = review.candidates[index]
                    Toggle(isOn: Binding(get: { !excluded.contains(index) }, set: { checked in
                        if checked { excluded.remove(index) } else { excluded.insert(index) }
                    })) {
                        VStack(alignment: .leading) {
                            Text(item.kind.rawValue).font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: item.text).lineLimit(2).help(item.text)
                        }
                    }
                }
                .frame(width: 235)
            }
            HStack {
                Button("전체 선택") { excluded.removeAll() }
                Button("선택 해제") { excluded = Set(review.candidates.indices) }
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("\(review.candidates.count - excluded.count)개 가리기") {
                    let selected = review.candidates.indices.filter { !excluded.contains($0) }
                    apply(selected.map { review.candidates[$0] })
                    dismiss()
                }
                .disabled(excluded.count == review.candidates.count)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 780, height: 500)
    }
}
