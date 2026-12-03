begin;

create schema fuera;
revoke all on schema fuera from public;

create table fuera.prompts (
  id integer generated always as identity primary key,
  body text unique not null
);
create table fuera.cards (
  id integer generated always as identity primary key,
  body text unique not null
);
create table fuera.rooms (
  code text primary key,
  host uuid not null,
  mode text not null check (mode in ('points','elimination')),
  phase text not null default 'lobby' check (phase in ('lobby','pick','vote','results','finished')),
  round_no integer not null default 0,
  prompt integer references fuera.prompts,
  deadline timestamptz,
  created_at timestamptz not null default now()
);
create table fuera.players (
  room text references fuera.rooms on delete cascade,
  id uuid,
  name text not null,
  score integer not null default 0,
  rerolls integer not null default 3,
  joined_at timestamptz not null default clock_timestamp(),
  primary key (room,id)
);
create unique index players_unique_name on fuera.players (room,lower(name));
create table fuera.hands (
  room text,
  player uuid,
  card integer references fuera.cards,
  burned boolean not null default false,
  primary key (room,card),
  foreign key (room,player) references fuera.players on delete cascade
);
create table fuera.plays (
  room text,
  player uuid,
  round_no integer,
  card integer not null references fuera.cards,
  id uuid not null default gen_random_uuid() unique,
  scored integer not null default 0,
  primary key (room,round_no,player),
  foreign key (room,player) references fuera.players on delete cascade
);
create table fuera.votes (
  room text,
  voter uuid,
  round_no integer,
  choice uuid not null references fuera.plays(id) on delete cascade,
  primary key (room,round_no,voter),
  foreign key (room,voter) references fuera.players on delete cascade
);
create table fuera.used_prompts (
  room text references fuera.rooms on delete cascade,
  prompt integer references fuera.prompts,
  primary key (room,prompt)
);

create function fuera.deal(p_room text, p_player uuid, p_count integer, p_exclude integer[] default '{}')
returns void language plpgsql set search_path = '' as $$
declare v_dealt integer;
begin
  insert into fuera.hands (room,player,card)
  select p_room,p_player,c.id
  from fuera.cards c
  where c.id <> all(p_exclude)
    and not exists (select 1 from fuera.hands h where h.room=p_room and h.card=c.id)
  order by random() limit p_count;
  get diagnostics v_dealt = row_count;
  if v_dealt <> p_count then
    raise exception 'Se han agotado las cartas del mazo.';
  end if;
end;
$$;

create function fuera.next_round(p_room text) returns void language plpgsql set search_path = '' as $$
declare v_prompt integer;
begin
  select id into v_prompt from fuera.prompts c
    where not exists (select 1 from fuera.used_prompts u where u.room=p_room and u.prompt=c.id)
    order by random() limit 1;
  if v_prompt is null then
    update fuera.rooms set phase='finished', deadline=null where code=p_room;
    return;
  end if;
  insert into fuera.used_prompts values (p_room,v_prompt);
  update fuera.rooms set phase='pick',round_no=round_no+1,prompt=v_prompt,
    deadline=clock_timestamp()+interval '30 seconds' where code=p_room;
end;
$$;

create function fuera.advance(p_room text) returns void language plpgsql set search_path = '' as $$
declare
  r fuera.rooms;
  v_eligible integer;
  v_plays integer;
  v_voteable integer;
  v_best integer;
  s record;
begin
  select * into r from fuera.rooms where code=p_room;
  if r.phase not in ('pick','vote') then return; end if;
  select count(distinct player) into v_eligible from fuera.hands where room=p_room and not burned;
  select count(*) into v_plays from fuera.plays where room=p_room and round_no=r.round_no;
  if r.phase='pick' then
    if r.deadline>clock_timestamp() and v_plays<v_eligible then return; end if;
    if v_plays=0 then
      update fuera.rooms set phase='results', deadline=null where code=p_room;
    else
      update fuera.rooms set phase='vote', deadline=clock_timestamp()+interval '30 seconds' where code=p_room;
      perform fuera.advance(p_room);
    end if;
    return;
  end if;
  select count(*) into v_voteable from fuera.players p
  where p.room=p_room and exists (
    select 1 from fuera.plays t where t.room=p_room and t.round_no=r.round_no and t.player<>p.id
  );
  if r.deadline>clock_timestamp() and v_voteable>
      (select count(*) from fuera.votes where room=p_room and round_no=r.round_no) then return; end if;

  update fuera.plays t set scored=(select count(*) from fuera.votes v where v.choice=t.id)
    where t.room=p_room and t.round_no=r.round_no;
  if r.mode='elimination' then
    for s in select player,card,scored from fuera.plays
      where room=p_room and round_no=r.round_no and scored>0
    loop
      update fuera.hands set burned=true where room=p_room and card in (
        select h.card from fuera.hands h where h.room=p_room and h.player=s.player and not h.burned
        order by (h.card=s.card) desc,random() limit s.scored
      );
    end loop;
    select count(distinct player) into v_eligible from fuera.hands where room=p_room and not burned;
  else
    select max(scored) into v_best from fuera.plays where room=p_room and round_no=r.round_no;
    update fuera.players p set score=score+1 where p.room=p_room and v_best>0 and exists (
      select 1 from fuera.plays t where t.room=p_room and t.round_no=r.round_no
        and t.player=p.id and t.scored=v_best
    );
  end if;
  update fuera.rooms set phase=case when
    (r.mode='elimination' and v_eligible<=1) or
    (r.mode='points' and exists(select 1 from fuera.players where room=p_room and score>=5))
    then 'finished' else 'results' end,
    deadline=null where code=p_room;
end;
$$;

create function public.fuera_game(
  p_action text, p_room text default null, p_name text default null,
  p_mode text default null, p_card integer default null,
  p_choice uuid default null, p_round integer default null
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid := auth.uid();
  v_room text := upper(btrim(p_room));
  v_name text := btrim(p_name);
  r fuera.rooms;
  v_hand integer[];
  v_count integer;
  v_reveal boolean;
begin
  if v_id is null then raise exception 'Abre una sesión de invitado.'; end if;
  if p_action in ('create','join') and (v_name is null or char_length(v_name) not between 1 and 20) then
    raise exception 'El nombre debe tener entre 1 y 20 caracteres.';
  end if;
  if p_action='create' then
    if p_mode is null or p_mode not in ('points','elimination') then raise exception 'Elige un modo.'; end if;
    loop
      v_room := upper(left(replace(gen_random_uuid()::text,'-',''),10));
      insert into fuera.rooms (code,host,mode) values (v_room,v_id,p_mode) on conflict do nothing;
      exit when found;
    end loop;
    insert into fuera.players (room,id,name) values (v_room,v_id,v_name);
  end if;
  select * into r from fuera.rooms where code=v_room for update;
  if not found then raise exception 'No encontramos esa sala.'; end if;
  if not exists (select 1 from fuera.players where room=v_room and id=v_id) then
    if p_action<>'join' or p_action is null then raise exception 'Únete a la sala para jugar.'; end if;
    if r.phase<>'lobby' then raise exception 'La partida ya ha empezado.'; end if;
    if (select count(*) from fuera.players where room=v_room)>=8 then raise exception 'La sala está llena.'; end if;
    if exists (select 1 from fuera.players where room=v_room and lower(name)=lower(v_name)) then
      raise exception 'Ese nombre ya está en uso.';
    end if;
    insert into fuera.players (room,id,name) values (v_room,v_id,v_name);
  end if;

  perform fuera.advance(v_room);
  select * into r from fuera.rooms where code=v_room;
  if p_action in ('start','next') then
    if r.host<>v_id then raise exception 'Solo el anfitrión puede avanzar la partida.'; end if;
    if p_action='start' then
      if r.phase<>'lobby' then raise exception 'La partida ya ha empezado.'; end if;
      if (select count(*) from fuera.players where room=v_room)<2 then raise exception 'Hacen falta al menos dos jugadores.'; end if;
      perform fuera.deal(v_room,id,6) from fuera.players where room=v_room order by joined_at;
    elsif r.phase<>'results' or p_round is distinct from r.round_no then
      raise exception 'La ronda sigue en curso o ya cambió.';
    end if;
    perform fuera.next_round(v_room);
  elsif p_action in ('play','reroll','vote') then
    if p_round is distinct from r.round_no or r.deadline is null or r.deadline<=clock_timestamp()
      or (p_action='vote' and r.phase<>'vote') or (p_action in ('play','reroll') and r.phase<>'pick') then
      raise exception 'La fase de la ronda ya ha cambiado.';
    end if;
    if p_action='vote' then
      if not exists (select 1 from fuera.plays where room=v_room and round_no=r.round_no
          and id=p_choice and player<>v_id) then raise exception 'Elige la carta de otro jugador.'; end if;
      insert into fuera.votes values (v_room,v_id,r.round_no,p_choice) on conflict do nothing;
      if not found then raise exception 'Ya has votado en esta ronda.'; end if;
    else
      if exists (select 1 from fuera.plays where room=v_room and round_no=r.round_no and player=v_id) then
        raise exception 'Ya has jugado una carta en esta ronda.';
      end if;
      if p_action='play' then
        if not exists (select 1 from fuera.hands where room=v_room and player=v_id and card=p_card and not burned) then
          raise exception 'Esa carta no está en tu mano.';
        end if;
        insert into fuera.plays (room,player,round_no,card) values (v_room,v_id,r.round_no,p_card);
      else
        select array_agg(card),count(*) into v_hand,v_count from fuera.hands
          where room=v_room and player=v_id and not burned;
        if r.mode<>'elimination' or v_count not between 1 and 2 then raise exception 'El cambio se habilita con una o dos cartas.'; end if;
        update fuera.players set rerolls=rerolls-1 where room=v_room and id=v_id and rerolls>0;
        if not found then raise exception 'Ya has usado tus tres cambios.'; end if;
        delete from fuera.hands where room=v_room and player=v_id and not burned;
        perform fuera.deal(v_room,v_id,v_count,v_hand);
      end if;
    end if;
  elsif p_action not in ('state','create','join') or p_action is null then
    raise exception 'Acción desconocida.';
  end if;
  perform fuera.advance(v_room);
  select * into r from fuera.rooms where code=v_room;
  v_reveal := r.phase in ('results','finished');

  return jsonb_build_object(
    'code',r.code,'mode',r.mode,'phase',r.phase,'round',r.round_no,'deadline',r.deadline,
    'serverTime',clock_timestamp(),'host',r.host=v_id,
    'prompt',(select body from fuera.prompts where id=r.prompt),
    'players',(select jsonb_agg(jsonb_build_object(
      'id',p.id,'name',p.name,'mine',p.id=v_id,'host',p.id=r.host,'score',p.score,
      'handSize',(select count(*) from fuera.hands h where h.room=v_room and h.player=p.id and not h.burned)
    ) order by p.joined_at,p.id) from fuera.players p where p.room=v_room),
    'hand',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'body',c.body) order by c.id)
      from fuera.hands h join fuera.cards c on c.id=h.card where h.room=v_room and h.player=v_id and not h.burned),'[]'),
    'rerolls',(select rerolls from fuera.players where room=v_room and id=v_id),
    'played',(select card from fuera.plays where room=v_room and round_no=r.round_no and player=v_id),
    'voted',(select choice from fuera.votes where room=v_room and round_no=r.round_no and voter=v_id),
    'entries',case when r.phase in ('vote','results','finished') then coalesce((
      select jsonb_agg(jsonb_build_object('id',t.id,'body',c.body,'mine',t.player=v_id,
        'author',case when v_reveal then p.name end,'votes',case when v_reveal then t.scored end
      ) order by t.id)
      from fuera.plays t join fuera.cards c on c.id=t.card
      join fuera.players p on p.room=t.room and p.id=t.player
      where t.room=v_room and t.round_no=r.round_no),'[]') else '[]'::jsonb end
  );
end;
$$;

revoke all on function public.fuera_game(text,text,text,text,integer,uuid,integer) from public,anon,authenticated;
grant execute on function public.fuera_game(text,text,text,text,integer,uuid,integer) to authenticated;

insert into fuera.prompts(body) values
('Todo iba bien en la comida familiar hasta que alguien sacó ___.'),
('La verdadera razón por la que cerró el videoclub fue ___.'),
('El ayuntamiento ha prohibido ___ los domingos.'),
('Mi nuevo trabajo consiste en supervisar ___.'),
('La última voluntad del abuelo fue dejarme ___.'),
('El peor nombre para un festival de verano sería ___.'),
('Mi plan de emergencia cabe en una mochila: agua, linterna y ___.'),
('El ascensor llevaba tres días estropeado por culpa de ___.'),
('Este año sustituimos el árbol de Navidad por ___.'),
('Para entrar al grupo de vecinos tienes que traer ___.'),
('La máquina del tiempo solo servía para evitar ___.'),
('El servicio premium incluye ___ sin publicidad.'),
('Mi yo del futuro me mandó una sola advertencia: aléjate de ___.'),
('La reunión habría durado cinco minutos de no ser por ___.'),
('El menú degustación termina con una versión deconstruida de ___.'),
('El regalo de boda venía con una garantía de dos años contra ___.'),
('En esta casa no se habla de política, religión ni de ___.'),
('La nueva atracción del parque temático se llama ___.'),
('En el rodaje utilizaron ___ para simular una persecución.'),
('Según mi reloj, mi principal fuente de estrés es ___.'),
('La excursión del colegio incluía una visita guiada a ___.'),
('En la tienda de segunda mano cambié mi monopatín por ___.'),
('La razón por la que me expulsaron del karaoke fue ___.'),
('Mi maleta llegó a su destino, pero dentro solo quedaba ___.'),
('Lo primero que haré cuando gane la lotería será comprar ___.'),
('Para este concurso de talentos he ensayado tres meses con ___.'),
('Mi mensaje de fuera de la oficina solo dice: «Estoy con ___».'),
('El pueblo se hizo famoso por su campeonato anual de ___.'),
('Mi compañía de seguros dice que no cubre ___.'),
('La siguiente actualización de la app incluirá un botón para desactivar ___.'),
('La cápsula del tiempo contenía fotos, monedas y ___.'),
('El jurado me dio un punto extra por incorporar ___.'),
('El último vagón del tren estaba reservado para ___.'),
('Hoy se ha cancelado la siesta municipal por ___.'),
('Lo que más eché de menos en el hotel fue ___.'),
('Antes de firmar, lee bien la cláusula sobre ___.'),
('Esta mañana el bar solo servía café y ___.'),
('La radio local interrumpió la emisión para anunciar ___.'),
('El premio del bingo solidario resultó ser ___.'),
('Lo único que pido en mi fiesta de cumpleaños es ___.');

insert into fuera.cards(body) values
('Un loro con contrato indefinido'), ('Una reunión que podía ser un emoji'),
('El drama de la última croqueta'), ('Un microondas con complejo de DJ'),
('Un GPS que te juzga'), ('Un tutorial de 45 minutos para abrir un bote'),
('Tres palomas en gabardina'), ('Un Excel con vida propia'),
('El audio de ocho minutos de tu tía'), ('Una tortilla con cláusula de confidencialidad'),
('Un robot aspirador que ha dimitido'), ('El recibo de una compra que nadie recuerda'),
('Una alarma de siesta'), ('Un jamón con guardaespaldas'),
('Siete kilos de confeti mal calculado'), ('La contraseña del wifi del vecino'),
('Un tupper sin tapa desde 2014'), ('Un manifiesto contra los despertadores'),
('Una cebolla con abogado'), ('La banda municipal ensayando a las seis'),
('Un influencer de persianas'), ('Un comodín para saltarse los lunes'),
('El campeonato autonómico de mirar obras'), ('La cola del súper que prometía ser rápida'),
('Un certificado oficial de haber madrugado'), ('La única silla que hace ruido'),
('Un exorcismo por videollamada'), ('Una felicitación en Comic Sans'),
('Un fantasma que cobra por horas'), ('Un kilo de patatas con pasaporte'),
('La croqueta que volvió del futuro'), ('Una alarma que detecta chistes malos'),
('Un cactus que pide espacio'), ('Una bicicleta estática con velocímetro trucado'),
('Un peregrinaje al enchufe más cercano'), ('Un bolso lleno de mandos sin pilas'),
('El primo que trae su propio aplauso'), ('Una consulta de tres minutos para elegir pizza'),
('Un segundo desayuno obligatorio'), ('Dieciocho opiniones sobre un solo semáforo'),
('Un karaoke para gente que solo tararea'), ('Una caja de cables de origen desconocido'),
('El manual de instrucciones del hielo'), ('Un calcetín que exige explicaciones'),
('Un carrito de la compra con carnet'), ('Un ferry lleno de patitos de goma'),
('La mesa plegable que nunca se pliega'), ('Un diploma por sobrevivir al grupo familiar'),
('Una radio que solo pronostica siesta'), ('Maratón nocturna de montaje de muebles'),
('Un bot que aplaude antes de tiempo'), ('Un ramo de churros a domicilio'),
('La épica final entre dos tostadoras'), ('Un paraguas exclusivo para sol'),
('El contrato de custodia de una planta'), ('Una estatua ecuestre de una cabra'),
('Un mapa del tesoro dibujado en una servilleta'), ('Una gazpachera con ruedas de competición'),
('La lista de reproducción de un cirujano de peluches'), ('Una multa por exceso de entusiasmo'),
('Un pingüino que finge ser camarero'), ('Una nevera que cobra alquiler'),
('La mascota oficial de un atasco'), ('Un concierto para timbres de bicicleta'),
('Un árbitro para elegir asiento'), ('Un máster en aparcar carros del súper'),
('La gandula con derechos de autor'), ('Una batidora de incógnito'),
('Una comisión para repartir los picos de pan'), ('Un rascacielos de quesitos'),
('Un pijama homologado para bodas'), ('El boletín oficial de los chismes del barrio'),
('Dos litros de colonia con olor a domingo'), ('Una cámara lenta solo para pelar mandarinas'),
('Una medalla al despiste honorable'), ('Un disfraz de pan de molde con capas'),
('Un documental sobre un mando perdido'), ('Una cuenta atrás para recalentar las sobras'),
('Un profesor de yoga para sillas de oficina'), ('La agenda secreta de una agenda de papel'),
('Un croissant con vocación de saxofonista'), ('Un buzón que pide propina'),
('La versión extendida del vals del ascensor'), ('Un sombrero que predice huelgas de palomas'),
('La gira de despedida de un ventilador'), ('La traducción simultánea de un bostezo'),
('Un tomate infiltrado en una macedonia'), ('El derecho a siesta por convenio'),
('Un maniquí con ansiedad escénica'), ('Un aplauso grabado en el parking'),
('Un caramelo que sabe a grapadora'), ('Un telescopio para cotillear las nubes'),
('La procesión anual de las bolsas reutilizables'), ('Una hoja de reclamaciones para el universo'),
('Un pimiento con carnet de socio'), ('Un contrato firmado con alioli');

commit;
