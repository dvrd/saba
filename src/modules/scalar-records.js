// Only snapshots created here can bypass reactive property reads. In particular,
// a frozen object supplied by a caller can still contain getters or be a Proxy.
const snapshots = new WeakSet();

function plainValue(value) {
  return typeof value === "string" || Number.isFinite(value);
}

export function isScalarRecord(value) {
  return snapshots.has(value);
}

// Descriptors decide. A trap that throws is not plain. A forwarding proxy is
// plain when it exposes data descriptors; nothing portable can see past them.
export function plainRecord(record, fields) {
  if (record === null || typeof record !== "object" || Array.isArray(record)) return false;
  let descriptors;
  try {
    descriptors = Object.getOwnPropertyDescriptors(record);
  } catch {
    return false;
  }
  for (const field of fields) {
    if (!Object.hasOwn(descriptors, field)) return false;
    const descriptor = descriptors[field];
    if (!Object.hasOwn(descriptor, "value") || !plainValue(descriptor.value)) return false;
  }
  return true;
}

export function scalarRecord(fields) {
  if (isScalarRecord(fields)) return fields;
  if (fields === null || typeof fields !== "object" || Array.isArray(fields)) {
    throw new TypeError("scalarRecord expects an object of finite numbers and strings.");
  }
  const record = Object.create(null);
  for (const name of Reflect.ownKeys(fields)) {
    const field = Object.getOwnPropertyDescriptor(fields, name);
    if (!field?.enumerable) continue;
    if (typeof name !== "string" || !Object.hasOwn(field, "value") || !plainValue(field.value)) {
      throw new TypeError("Scalar fields must be own data properties containing finite numbers or strings.");
    }
    record[name] = field.value;
  }
  Object.freeze(record);
  snapshots.add(record);
  return record;
}
