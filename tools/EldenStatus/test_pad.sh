#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^final class PadDriver/,$d' EldenPad.swift > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'TESTS'
// Initial grant, denial after an update, and revocation while running.
assert(padCanPostEvents(requestIfNeeded:true, check:{true}, request:{fatalError()}))
assert(padCanPostEvents(requestIfNeeded:true, check:{false}, request:{true}))
assert(!padCanPostEvents(requestIfNeeded:true, check:{false}, request:{false}))
assert(!padCanPostEvents(requestIfNeeded:false, check:{false}, request:{fatalError()}))
assert(padCanPostEvents(requestIfNeeded:false, check:{true}, request:{fatalError()}))
print("pad permission checks passed")
var g=PadGesture()
func go(_ x:Int,_ count:Int,_ t:Double) -> [PadGesture.Output] {
    g.frame(CGPoint(x:x,y:10),ids:(1<<count)-1,now:t)
}
assert(go(2,1,0)==[])
assert(go(2,0,0.12)==[.button(true,1),.button(false,1)])
assert(go(2,1,0.28)==[.button(true,2)])
assert(go(30,1,0.35).count==1)
assert(go(30,0,0.5)==[.button(false,2)])
assert(go(30,2,1)==[])
assert(go(30,0,1.1)==[.secondary])
assert(go(20,2,2)==[])
assert(go(40,2,2.2).count==1)
assert(go(40,0,2.3)==[])
assert(go(20,3,3)==[])
assert(go(140,3,3.2)==[.swipe(123)])
assert(go(150,0,3.4)==[])
for r in [0,90,180,270] {
    let p=PadGesture.contact(0.25,0.75,r)
    assert(PadGesture.contact(p.x,p.y,360-r)==CGPoint(x:0.25,y:0.75))
}
// Rotation while a finger is down must suppress contacts until all fingers lift (no stray click).
assert(go(10,1,4.0)==[])
g.cancelActive()
g.cancelActive() // More than one display notification can arrive before lift.
assert(go(10,1,4.05)==[])
assert(go(10,0,4.10)==[])
assert(go(10,1,4.20)==[])
assert(go(10,0,4.30)==[.button(true,1),.button(false,1)])
// Multi-display pointer clamping must allow entering secondary displays.
let displays = [CGRect(x:0,y:0,width:1000,height:600), CGRect(x:1000,y:0,width:1920,height:1080)]
assert(PadGesture.clampPointer(CGPoint(x:1500,y:500), displays: displays) == CGPoint(x:1500,y:500))
assert(PadGesture.clampPointer(CGPoint(x:3200,y:500), displays: displays) == CGPoint(x:2919,y:500))
print("gestures passed")
TESTS
swiftc "$tmp/main.swift" -o "$tmp/test"
"$tmp/test"
