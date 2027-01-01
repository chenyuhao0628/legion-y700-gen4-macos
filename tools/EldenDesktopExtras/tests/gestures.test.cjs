// SPDX-License-Identifier: BSD-2-Clause-Patent
'use strict'
const fs = require('node:fs')
const path = require('node:path')
const vm = require('node:vm')
const assert = require('node:assert/strict')

const root = path.join(__dirname, '..')
const context = vm.createContext({ ObjC: { import() {} } })
function load(name, end) {
    const file = fs.readFileSync(path.join(root, name + '.js'), 'utf8')
    const marker = file.indexOf(end)
    assert.ok(marker > 0, name + '.js 缺少加载边界')
    vm.runInContext(file.slice(0, marker), context, { filename: name + '.js' })
}
load('Gestures', 'var scaleTimeout')
load('tablet', 'function gesturePrefs()')
const core = context.core

let passed = 0
function check(name, fn) {
    fn()
    passed += 1
    console.log('ok ' + passed + ' - ' + name)
}

check('nine gesture inputs', () => assert.equal(core.items.length, 9))
check('eleven actions and Chinese label round-trip', () => {
    assert.equal(core.actions.length, 11)
    for (const [id, label] of core.actions) {
        assert.equal(core.actionLabel(id), label)
        assert.equal(core.actionIdByLabel(label), id)
    }
})
check('three inner-display scales and default fallback', () => {
    assert.deepEqual(Array.from(core.scales, item => item.percent), [200, 225, 250])
    const fallback = core.defaults()
    assert.equal(fallback.gesture.items.up, 'desktop')
    assert.equal(fallback.gesture.items.hold, 'shelf')
    assert.equal(fallback.gesture.items.switcher, 'switcher')
    assert.equal(fallback.gesture.enabled, true)
})
check('empty and invalid JSON fall back safely', () => {
    assert.equal(core.parse('{').status, 'invalid')
    assert.equal(core.parse('').status, 'empty')
    assert.equal(core.parse('[]').status, 'invalid')
    assert.deepEqual(JSON.parse(JSON.stringify(core.parse('{').state)), JSON.parse(JSON.stringify(core.defaults())))
})
check('nine inputs x eleven actions serialize and parse compatibly', () => {
    const doc = core.defaults()
    doc.autoMaximize = false
    doc.libraryTouch = false
    for (const [item] of core.items) {
        for (const [action] of core.actions) {
            doc.gesture.items[item] = action
            const encoded = core.serialize(core.document(doc, { extension: true }))
            const read = context.parseGestureState(encoded)
            assert.equal(read.items[item], action)
            assert.equal(read.autoMaximize, false)
            assert.equal(read.libraryTouch, false)
            assert.equal(core.parse(encoded).document.extension, true)
        }
    }
})
check('unknown mappings fall back and null/false disable', () => {
    const parsed = core.parse(JSON.stringify({
        autoMaximize: false,
        libraryTouch: false,
        gesture: { enabled: false, items: { up: 'unknown', down: null, left: false, tap: 'pinyin' } }
    })).state
    assert.equal(parsed.autoMaximize, false)
    assert.equal(parsed.libraryTouch, false)
    assert.equal(parsed.gesture.enabled, false)
    assert.equal(parsed.gesture.items.up, 'desktop')
    assert.equal(parsed.gesture.items.down, 'none')
    assert.equal(parsed.gesture.items.left, 'none')
    assert.equal(parsed.gesture.items.tap, 'pinyin')
})
console.log('Verified ' + passed + ' gesture test groups; 9 inputs x 11 actions = 99 mapping round-trips')
