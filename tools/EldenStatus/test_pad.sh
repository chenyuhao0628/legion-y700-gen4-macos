#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^final class PadDriver/,$d' EldenPad.swift > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'TESTS'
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
assert(go(1,1,4)==[])
assert(go(1,0,4.1).count==2)
assert(go(1,1,4.2)==[.button(true,2)])
g.displayChanged()
assert(!g.dragging && go(1,1,4.25)==[])
g.displayChanged()
assert(go(80,2,4.3)==[] && go(82,1,4.4)==[] && go(82,0,4.5)==[])
assert(go(2,1,4.6)==[] && go(2,0,4.7)==[.button(true,1),.button(false,1)])
let displays=[CGRect(x:0,y:0,width:800,height:600),CGRect(x:-640,y:100,width:640,height:480)]
assert(pointerLocation(CGPoint(x:-99,y:200),displays:displays)==CGPoint(x:-99,y:200))
assert(pointerLocation(CGPoint(x:-800,y:50),displays:displays)==CGPoint(x:-640,y:100))
assert(pointerLocation(CGPoint(x:-5,y:20),displays:displays)==CGPoint(x:0,y:20))
for r in [0,90,180,270] {
    let p=PadGesture.contact(0.25,0.75,r)
    assert(PadGesture.contact(p.x,p.y,360-r)==CGPoint(x:0.25,y:0.75))
}
print("gestures passed")
TESTS
swiftc "$tmp/main.swift" -o "$tmp/test"
"$tmp/test"
