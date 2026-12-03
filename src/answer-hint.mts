type Answer = { id: number; body: string };
type Hint = { advice: string; cardId: number | null };

const food = /^(?:(?:un[ao]?s?|el|l[ao]s?|dos|tres) )?(?:(?:kilo|ramo|plato|carton) de )?(?:aceitunas?|bocadillos?|caramelos?|cebollas?|churros?|croissants?|croquetas?|fuet|gazpacho|jamon|lentejas?|paellas?|patatas?|pimientos?|pizzas?|pollo|quesitos?|roscones|roscon|tomates?|tortillas?)\b/;
const character = /^(?:(?:un[ao]?s?|el|l[ao]s?|dos|tres) )?(?:abuel[ao]s?|administrador|arbitro|auronplay|belen esteban|concejal|cunado|david broncano|fantasma|felipe gonzalez|ibai|illojuan|influencer|jose mota|lamine yamal|loro|los javis|mariano rajoy|palomas?|pedro sanchez|pinguino|primo|profesor|robot|rosalia|vecin[ao])\b/;

const themes = [
  {
    question: /\b(?:grupo de vecinos|junta de vecinos|bloque|comunidad de vecinos)\b/,
    answer: /\b(?:administrador de fincas|derrama|grupo de whatsapp|humedades|junta de vecinos|taladra|vecinos?|wifi)\b/,
    advice: 'Busca algo que podría acabar en el chat de los vecinos.',
  },
  {
    question: /\b(?:ave|cercanias|inforenfe|tren|vagon)\b/,
    answer: /\b(?:abono transporte|atocha|autobus|cercanias|ferrocarril|tren|vagon)\b/,
    advice: 'Prueba con algo que te recuerde a un viaje en tren.',
  },
  {
    question: /\b(?:benidorm fest|concurso de talentos|festival|karaoke|rodaje)\b/,
    answer: /\b(?:banda|casting|concierto|dj|karaoke|musical|saxofonista|teatro|vals)\b/,
    advice: 'Busca algo que te imagines en un escenario.',
  },
  {
    question: /\b(?:congreso|debate electoral|moncloa|ministro)\b/,
    answer: /\b(?:consejo de ministros|concejal|felipe gonzalez|hacienda|mariano rajoy|mocion|pedro sanchez)\b/,
    advice: 'Prueba con una referencia política o una salida absurda.',
  },
  {
    question: /\b(?:app|servicio premium|tiktok|twitch|videoclub)\b/,
    answer: /\b(?:bot|codigo qr|directo|emoji|influencer|minecraft|tiktok|twitch|videollamada|wifi)\b/,
    advice: 'Prueba con algo que te imagines en una pantalla.',
  },
  {
    question: /\b(?:amigo invisible|cabalgata|navidad|nochebuena|reyes magos)\b/,
    answer: /\b(?:cabalgata|cesta de navidad|nochebuena|regalo|roscon)\b/,
    advice: 'Busca algo que podría acabar de regalo.',
  },
  {
    question: /\b(?:clausula|contrato|garantia|seguros)\b/,
    answer: /\b(?:abogado|certificado|clausula|contrato|convenio|reclamaciones)\b/,
    advice: 'Prueba con una carta que suene a papeleo.',
  },
];

function normalize(text: string): string {
  return text.toLowerCase().normalize('NFD').replace(/\p{M}/gu, '');
}

export function suggestAnswer(
  prompt: string, slot: number, hand: readonly Answer[], selected: readonly number[],
): Hint | null {
  const question = normalize(prompt);
  const fragments = question.split('___');
  const before = fragments[slot] ?? '';
  const after = fragments[slot + 1] ?? '';
  const needsCharacter = /(?:firmado por|moderador sera|nombrando a|replica lo abre)\s*$/.test(before)
    || /\bcombate principal sera\b/.test(question)
    || /^¿quien\b/.test(question);
  const needsFood = /^\s*(?:de primero|de segundo|de postre|en la fiambrera)\b/.test(after)
    || /\b(?:menu degustacion|plato que combine|solo servia cafe y|comido bien basta con rechazar)\b/.test(question);
  const rule = needsCharacter
    ? { answer: character, advice: 'Prueba con alguien que pueda hacer ese papel.' }
    : needsFood
      ? { answer: food, advice: 'Prueba con algo que se pueda comer.' }
      : themes.find(theme => theme.question.test(question));

  if (!rule) return null;
  const match = hand.find(card => !selected.includes(card.id) && rule.answer.test(normalize(card.body.trim())));
  return { advice: rule.advice, cardId: match?.id ?? null };
}
