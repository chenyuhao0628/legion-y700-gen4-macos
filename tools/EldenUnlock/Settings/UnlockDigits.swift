// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI

struct UnlockDigits: View {
    @Binding var digits: String
    let accept: (String) -> Void
    var body: some View {
        VStack(spacing: 10) {
            Text(String(repeating:"●", count:digits.count)).font(.title2).tracking(7).frame(height:26)
                .accessibilityLabel("已输入 \(digits.count) 位")
            Grid(horizontalSpacing:10, verticalSpacing:8) {
                ForEach(0..<4) { r in
                    GridRow {
                        ForEach(0..<3) { c in
                            let n = r * 3 + c + 1
                            Button {
                                if n == 10 { if !digits.isEmpty { digits.removeLast() } }
                                else if n == 12 { accept(digits) }
                                else if digits.count < 8 { digits += String(n == 11 ? 0 : n) }
                            } label: {
                                Group {
                                    if n == 10 { Image(systemName:"delete.left").accessibilityLabel("退格") }
                                    else if n == 12 { Image(systemName:"arrow.right").accessibilityLabel("继续") }
                                    else { Text(String(n == 11 ? 0 : n)) }
                                }.font(.title2).frame(width:64,height:39)
                            }
                            .buttonStyle(.glass)
                            .disabled(n == 12 ? digits.count < 4 : n == 10 ? digits.isEmpty : digits.count >= 8)
                        }
                    }
                }
            }
        }
    }

}
