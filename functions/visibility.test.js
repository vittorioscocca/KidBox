const test = require("node:test");
const assert = require("node:assert/strict");
const {membersWhoCanSee} = require("./visibility");

const others = ["anna", "luca", "marco"];
const scoped = (visibilityScope, visibilityMemberIds) =>
  ({visibilityScope, visibilityMemberIds});

test("famiglia, assente o sconosciuto: li avvisa tutti", () => {
  assert.deepEqual(membersWhoCanSee(scoped("family"), others), others);
  assert.deepEqual(membersWhoCanSee({}, others), others);
  assert.deepEqual(membersWhoCanSee(scoped("boh"), others), others);
  assert.deepEqual(membersWhoCanSee(null, others), others);
});

test("«Solo io»: non avvisa nessuno", () => {
  assert.deepEqual(membersWhoCanSee(scoped("private"), others), []);
  // Anche con una lista di membri per errore: private vince.
  assert.deepEqual(membersWhoCanSee(scoped("private", ["anna"]), others), []);
});

test("«Membri selezionati»: avvisa solo i selezionati", () => {
  assert.deepEqual(
      membersWhoCanSee(scoped("members", ["luca"]), others), ["luca"]);
  const chosen = scoped("members", ["luca", "marco", "estraneo"]);
  assert.deepEqual(membersWhoCanSee(chosen, others), ["luca", "marco"]);
});

test("«Membri selezionati» senza lista valida: nessuno", () => {
  assert.deepEqual(membersWhoCanSee(scoped("members"), others), []);
  assert.deepEqual(membersWhoCanSee(scoped("members", []), others), []);
  assert.deepEqual(membersWhoCanSee(scoped("members", "luca"), others), []);
});
