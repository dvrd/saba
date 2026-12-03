import test from 'node:test';
import assert from 'node:assert/strict';
import { load } from './load.mjs';

const { plainRecord } = await load('scalar-records.js');
const { registerSlotRow } = await load('dom.js');
const { mountSlotWindow } = await load('slot-window.js');

const fields = ['id', 'n'];

test('a plain record is own data of strings and finite numbers', () => {
  assert.equal(plainRecord({ id: 'a', n: 1 }, fields), true);
  assert.equal(plainRecord(Object.freeze({ id: 'a', n: 1 }), fields), true);

  const getter = { n: 1 };
  Object.defineProperty(getter, 'id', { get: () => 'a', enumerable: true });
  assert.equal(plainRecord(getter, fields), false, 'a getter is not plain');

  assert.equal(plainRecord({ id: 'a', n: NaN }, fields), false, 'NaN is not plain');
  assert.equal(plainRecord({ id: 'a', n: new Number(1) }, fields), false, 'a number object is not plain');
  assert.equal(plainRecord({ id: 'a' }, fields), false, 'a missing field is not plain');
  assert.equal(plainRecord(null, fields), false);
  assert.equal(plainRecord(['a', 1], fields), false);

  const hidden = new Proxy({ id: 'a', n: 1 }, {
    getOwnPropertyDescriptor() { throw new Error('hidden'); },
  });
  assert.equal(plainRecord(hidden, fields), false, 'a throwing descriptor trap is not plain');

  const accessor = new Proxy({ id: 'a', n: 1 }, {
    getOwnPropertyDescriptor(target, key) {
      if (key === 'id') return { configurable: true, enumerable: true, get: () => 'a' };
      return Reflect.getOwnPropertyDescriptor(target, key);
    },
  });
  assert.equal(plainRecord(accessor, fields), false, 'an accessor descriptor is not plain');

  assert.equal(plainRecord(new Proxy({ id: 'a', n: 1 }, {}), fields), true, 'a forwarding proxy is plain');
});

test('a plain slot record uses the row writer and a getter still binds', () => {
  class Node {
    constructor() { this.childNodes = []; this.parentNode = null; }
    append(...nodes) {
      for (const node of nodes) {
        node.remove();
        node.parentNode = this;
        this.childNodes.push(node);
      }
    }
    remove() {
      const parent = this.parentNode;
      if (!parent) return;
      const index = parent.childNodes.indexOf(this);
      if (index >= 0) parent.childNodes.splice(index, 1);
      this.parentNode = null;
    }
  }
  class Element extends Node {
    setAttribute(name, value) { this.attributes = { ...this.attributes, [name]: String(value) }; }
    insertBefore(node, before) {
      node.remove();
      node.parentNode = this;
      if (before == null) this.childNodes.push(node);
      else this.childNodes.splice(this.childNodes.indexOf(before), 0, node);
    }
  }
  class Text extends Node {
    constructor(data) { super(); this.data = data ?? ''; }
  }
  globalThis.Node = Node;
  globalThis.Element = Element;
  globalThis.Text = Text;
  globalThis.MutationObserver = class {
    observe() {}
    disconnect() {}
    takeRecords() { return []; }
  };

  let rendered = 0;
  const writes = [];
  function Row() {
    rendered++;
    throw new Error('binding path');
  }
  registerSlotRow(Row, {
    tag: 'div', attrs: {}, fields,
    write(element, text, record) {
      writes.push(record);
      text.data = record.id;
      element.setAttribute('data-n', record.n);
    },
  });
  const host = new Element();
  host.namespaceURI = 'http://www.w3.org/1999/xhtml';
  host.ownerDocument = {
    createElement: () => new Element(),
    createTextNode: data => new Text(data),
  };
  const view = mountSlotWindow(host, Row);

  const plain = { id: 'a', n: 1 };
  view.replace(0, [plain]);
  assert.equal(rendered, 0, 'a plain record does not call prepareSlotBindings');
  assert.deepEqual(writes, [plain]);
  assert.equal(host.childNodes[0].childNodes[0].data, 'a');

  const forwarded = new Proxy({ id: 'b', n: 2 }, {});
  view.replace(0, [forwarded]);
  assert.equal(rendered, 0, 'a forwarding proxy does not need a binding');
  assert.equal(writes.at(-1), forwarded);
  assert.equal(host.childNodes[0].childNodes[0].data, 'b');

  const getter = { n: 3 };
  Object.defineProperty(getter, 'id', { get: () => 'c', enumerable: true });
  assert.throws(() => view.replace(0, [getter]), /binding path/);
  assert.equal(rendered, 1, 'a getter record still prepares bindings');
  assert.equal(writes.length, 2, 'a getter record does not use the row writer');
});
