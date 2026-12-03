import assert from 'node:assert/strict';
import { test } from 'node:test';
import { suggestAnswer } from '../src/answer-hint.mts';

const hand = [
  { id: 1, body: 'Una abuela que te guarda croquetas' },
  { id: 2, body: 'La tortilla sin cebolla' },
  { id: 3, body: 'Un roscón con el muñeco de Hacienda' },
  { id: 4, body: 'Un pingüino que finge ser camarero' },
  { id: 5, body: 'Una junta de vecinos con VAR' },
];

test('la pista del menú usa cartas de comida distintas para cada hueco', () => {
  const prompt = 'El menú incluye ___ de primero, ___ de segundo y ___ de postre.';
  assert.equal(suggestAnswer(prompt, 0, hand, [])?.cardId, 2);
  assert.equal(suggestAnswer(prompt, 1, hand, [2])?.cardId, 3);
  assert.equal(suggestAnswer(prompt, 2, hand, [2, 3])?.cardId, null);
});

test('la pista distingue la temática de un hueco que pide un personaje', () => {
  const prompt = 'Mi madre ha descubierto Twitch. Su primer directo será ___ y el moderador será ___.';
  const options = [...hand, { id: 6, body: 'Un bot que aplaude antes de tiempo' }];
  assert.equal(suggestAnswer(prompt, 0, options, [])?.cardId, 6);
  assert.equal(suggestAnswer(prompt, 1, options, [1])?.cardId, 4);
});

test('la pista temática deja la mano intacta y omite frases demasiado abiertas', () => {
  const prompt = 'Para entrar al grupo de vecinos tienes que traer ___.';
  assert.equal(suggestAnswer(prompt, 0, hand, [])?.cardId, 5);
  assert.deepEqual(hand.map(card => card.id), [1, 2, 3, 4, 5]);
  assert.equal(suggestAnswer('Lo único que pido es ___.', 0, hand, []), null);
});
