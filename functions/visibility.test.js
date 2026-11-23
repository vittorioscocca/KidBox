const test = require("node:test");
const assert = require("node:assert/strict");
const {membersWhoCanSee, canSee} = require("./visibility");

const others = ["anna", "luca", "marco"];
const scoped = (visibilityScope, visibilityMemberIds) =>
  ({visibilityScope, visibilityMemberIds});

test("famiglia, assente o sconosciuto: li avvisa tutti", () => {
  assert.deepEqual(membersWhoCanSee(scoped("family"), others), others);
  assert.deepEqual(membersWhoCanSee({}, others), others);
  assert.deepEqual(membersWhoCanSee(scoped("boh"), others), others);
  assert.deepEqual(membersWhoCanSee(null, others), others);
});

test("biglietti del Wallet: assente o sconosciuto vale «Solo io»", () => {
  assert.deepEqual(membersWhoCanSee({}, others, "private"), []);
  assert.deepEqual(membersWhoCanSee(null, others, "private"), []);
  assert.deepEqual(membersWhoCanSee(scoped("boh"), others, "private"), []);
  assert.deepEqual(membersWhoCanSee(scoped(" "), others, "private"), []);
  // Una scelta esplicita vince sul ripiego.
  assert.deepEqual(
      membersWhoCanSee(scoped("family"), others, "private"), others);
  assert.deepEqual(
      membersWhoCanSee(scoped("members", ["luca"]), others, "private"),
      ["luca"]);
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

test("canSee: il creatore vede sempre, gli altri secondo la visibilità", () => {
  const todo = (visibilityScope, visibilityMemberIds) =>
    ({createdBy: "anna", visibilityScope, visibilityMemberIds});
  // Famiglia, assente o sconosciuto: vede chiunque.
  assert.equal(canSee(todo("family"), "luca"), true);
  assert.equal(canSee({createdBy: "anna"}, "luca"), true);
  // «Solo io»: solo chi l'ha creato.
  assert.equal(canSee(todo("private"), "anna"), true);
  assert.equal(canSee(todo("private"), "luca"), false);
  // «Membri selezionati»: i selezionati e il creatore.
  assert.equal(canSee(todo("members", ["luca"]), "luca"), true);
  assert.equal(canSee(todo("members", ["luca"]), "marco"), false);
  assert.equal(canSee(todo("members", []), "anna"), true);
  // Senza utente: no. Senza documento vale il ripiego (famiglia).
  assert.equal(canSee(todo("family"), ""), false);
  assert.equal(canSee(null, "luca"), true);
});
