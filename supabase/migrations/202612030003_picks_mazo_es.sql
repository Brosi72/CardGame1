begin;

alter table fuera.prompts add column pick_count smallint not null default 1 check (pick_count between 1 and 3);
alter table fuera.rooms add column pick_limit smallint not null default 1 check (pick_limit between 1 and 3);
alter table fuera.plays
  add column second_card integer references fuera.cards,
  add column third_card integer references fuera.cards;

create or replace function fuera.next_round(p_room text) returns void language plpgsql set search_path = '' as $$
declare
  v_prompt integer;
  v_capacity integer;
  v_mode text;
begin
  select mode,pick_limit into v_mode,v_capacity from fuera.rooms where code=p_room;
  if v_mode='elimination' then
    select least(v_capacity,coalesce(min(hand_size),1)) into v_capacity from (
      select count(*) as hand_size from fuera.hands
      where room=p_room and not burned group by player
    ) as active_hands;
  end if;
  select id into v_prompt from fuera.prompts c
    where c.pick_count<=v_capacity
      and not exists (select 1 from fuera.used_prompts u where u.room=p_room and u.prompt=c.id)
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

create or replace function fuera.advance(p_room text) returns void language plpgsql set search_path = '' as $$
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
    for s in select player,card,second_card,third_card,scored from fuera.plays
      where room=p_room and round_no=r.round_no and scored>0
    loop
      update fuera.hands set burned=true where room=p_room and card in (
        select h.card from fuera.hands h where h.room=p_room and h.player=s.player and not h.burned
        order by array_position(array[s.card,s.second_card,s.third_card],h.card) nulls last,random() limit s.scored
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

create or replace function public.fuera_game_v2(
  p_action text, p_room text default null, p_name text default null,
  p_mode text default null, p_cards integer[] default null,
  p_choice uuid default null, p_round integer default null, p_multi boolean default true
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid := auth.uid();
  v_room text := upper(btrim(p_room));
  v_name text := btrim(p_name);
  r fuera.rooms;
  v_hand integer[];
  v_count integer;
  v_reveal boolean;
  v_pick integer;
begin
  if v_id is null then raise exception 'Abre una sesión de invitado.'; end if;
  if p_action in ('create','join') and (v_name is null or char_length(v_name) not between 1 and 20) then
    raise exception 'El nombre debe tener entre 1 y 20 caracteres.';
  end if;
  if p_action='create' then
    if p_mode is null or p_mode not in ('points','elimination') then raise exception 'Elige un modo.'; end if;
    loop
      v_room := upper(left(replace(gen_random_uuid()::text,'-',''),10));
      insert into fuera.rooms (code,host,mode,pick_limit) values (v_room,v_id,p_mode,case when p_multi then 3 else 1 end) on conflict do nothing;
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
        select pick_count into v_pick from fuera.prompts where id=r.prompt;
        if array_ndims(p_cards) is distinct from 1 or array_lower(p_cards,1) is distinct from 1
            or cardinality(p_cards)<>v_pick then
          raise exception 'Elige % cartas para esta ronda.', v_pick;
        end if;
        select count(*) into v_count from fuera.hands
          where room=v_room and player=v_id and card=any(p_cards) and not burned;
        if v_count<>v_pick then
          raise exception 'Elige cartas distintas de tu mano.';
        end if;
        insert into fuera.plays (room,player,round_no,card,second_card,third_card)
          values (v_room,v_id,r.round_no,p_cards[1],p_cards[2],p_cards[3]);
        if r.mode='points' then
          delete from fuera.hands where room=v_room and player=v_id and card=any(p_cards);
          select array_agg(used.card) into v_hand from fuera.plays t
            cross join lateral unnest(array[t.card,t.second_card,t.third_card]) as used(card)
            where t.room=v_room and t.round_no=r.round_no and used.card is not null;
          perform fuera.deal(v_room,v_id,v_pick,v_hand);
        end if;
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
    'pickCount',coalesce((select pick_count from fuera.prompts where id=r.prompt),1),
    'players',(select jsonb_agg(jsonb_build_object(
      'id',p.id,'name',p.name,'mine',p.id=v_id,'host',p.id=r.host,'score',p.score,
      'handSize',(select count(*) from fuera.hands h where h.room=v_room and h.player=p.id and not h.burned)
    ) order by p.joined_at,p.id) from fuera.players p where p.room=v_room),
    'hand',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'body',c.body) order by c.id)
      from fuera.hands h join fuera.cards c on c.id=h.card where h.room=v_room and h.player=v_id and not h.burned),'[]'),
    'rerolls',(select rerolls from fuera.players where room=v_room and id=v_id),
    'played',(select card from fuera.plays where room=v_room and round_no=r.round_no and player=v_id),
    'playedCards',coalesce((select array_remove(array[card,second_card,third_card],null)
      from fuera.plays where room=v_room and round_no=r.round_no and player=v_id),'{}'::integer[]),
    'voted',(select choice from fuera.votes where room=v_room and round_no=r.round_no and voter=v_id),
    'entries',case when r.phase in ('vote','results','finished') then coalesce((
      select jsonb_agg(jsonb_build_object('id',t.id,'body',concat_ws(' / ',c.body,c2.body,c3.body),
        'answers',array_remove(array[c.body,c2.body,c3.body],null),'mine',t.player=v_id,
        'author',case when v_reveal then p.name end,'votes',case when v_reveal then t.scored end
      ) order by t.id)
      from fuera.plays t join fuera.cards c on c.id=t.card
      left join fuera.cards c2 on c2.id=t.second_card
      left join fuera.cards c3 on c3.id=t.third_card
      join fuera.players p on p.room=t.room and p.id=t.player
      where t.room=v_room and t.round_no=r.round_no),'[]') else '[]'::jsonb end
  );
end;
$$;

revoke all on function public.fuera_game_v2(text,text,text,text,integer[],uuid,integer,boolean) from public,anon,authenticated;
grant execute on function public.fuera_game_v2(text,text,text,text,integer[],uuid,integer,boolean) to authenticated;

create or replace function public.fuera_game(
  p_action text, p_room text default null, p_name text default null,
  p_mode text default null, p_card integer default null,
  p_choice uuid default null, p_round integer default null
) returns jsonb language sql set search_path = '' as $$
  select public.fuera_game_v2(p_action,p_room,p_name,p_mode,
    case when p_card is not null then array[p_card] end,p_choice,p_round,false);
$$;

insert into fuera.prompts(body,pick_count) values
('La Moncloa ha zanjado la polémica nombrando a ___ ministro honorario.',1),
('Ibai anuncia una nueva Velada. El combate principal será ___ contra ___, a tres asaltos.',2),
('La junta de vecinos de mi bloque empezó por ___ y acabó votando a favor de ___.',2),
('El pregón de mi pueblo iba sobre ___, pero alguien enchufó por error ___.',2),
('En la próxima temporada de La que se avecina, el ascensor solo funciona a cambio de ___.',1),
('La próxima pregunta del Congreso será sobre ___. El turno de réplica lo abre ___.',2),
('Para que mi abuela diga que no he comido bien basta con rechazar ___.',1),
('El perfil de InfoRenfe confirma que el retraso lo causó ___ y que nos compensarán con ___.',2),
('En la gala del Benidorm Fest, España ha enviado ___ y la puesta en escena consiste en ___.',2),
('A falta de presupuesto para la cabalgata, los Reyes Magos han traído ___.',1),
('El jurado de MasterChef ha pedido un plato que combine ___, ___ y ___ sin que lo vea sanidad.',3),
('La DGT recomienda llevar ___ en verano por si te quedas tirado en la A-3.',1),
('Mi madre ha descubierto Twitch. Su primer directo será ___ y el moderador será ___.',2),
('Para independizarme en Madrid solo necesito ___, ___ y un aval firmado por ___.',3),
('Para inaugurar el AVE del pueblo han cortado una cinta hecha de ___.',1),
('El algoritmo de TikTok me ha diagnosticado ___ y me receta ___ tres veces al día.',2),
('En la primera cita dije que me gustaba ___. En la segunda apareció con ___.',2),
('Este año el amigo invisible de la oficina tiene un límite de diez euros y la temática es ___.',1),
('En mi barrio se consideran deportes olímpicos ___, ___ y ___.',3),
('El trueque oficial de las fiestas del pueblo es ___ a cambio de ___.',2),
('En vez de discursos, el próximo debate electoral se decidirá con ___.',1),
('El bingo de Nochebuena no da dinero. La línea se paga con ___ y el bingo con ___.',2),
('El menú del día incluye ___ de primero, ___ de segundo y ___ de postre.',3),
('El rosco de Pasapalabra se ha quedado atascado en una pregunta sobre ___.',1),
('La única manera de que todo el bar se calle a la vez es anunciar ___.',1),
('Para desbloquear la versión española de supervivencia en un reality hay que superar ___ y ___.',2),
('Mi compañero de piso me debe tres meses de alquiler y pretende pagarme con ___.',1),
('La vuelta al cole me pilló con ___ en la mochila y ___ en la fiambrera.',2);

insert into fuera.cards(body) values
('Ibai retransmitiendo la cola de la pescadería'),
('IlloJuan comentando en directo una inspección de la ITV'),
('AuronPlay moderando el grupo de WhatsApp de la comunidad'),
('Belén Esteban explicando los tipos de interés con una bolsa de pipas'),
('Los Javis convirtiendo una derrama en un musical'),
('Rosalía versionando la melodía del repartidor de butano'),
('David Broncano interrogando a una máquina de tabaco que no da cambio'),
('Lamine Yamal regateando a tres comerciales de fibra'),
('Pedro Sánchez inaugurando una rotonda de Playmobil'),
('Mariano Rajoy narrando un tutorial de Minecraft'),
('Felipe González repartiendo turnos para bajar la basura'),
('Una moción de censura contra quien calienta pescado en el microondas'),
('Un Consejo de Ministros reunido en la terraza del bar de abajo'),
('Una derrama pagada en cromos de la Liga'),
('Una junta de vecinos con VAR'),
('Un administrador de fincas que manda sus audios a velocidad 0,5'),
('Un problema de humedades con club de fans'),
('Un vecino que taladra por suscripción'),
('La croqueta del menú infantil con mejor pensión que tú'),
('Un bocadillo de calamares que pide cita previa'),
('La tortilla sin cebolla que arruinó la cena de Nochebuena'),
('La paella de un guiri que cree que el chorizo es una especia'),
('Un fuet que lleva tres oficinas viajando en la misma cesta de Navidad'),
('El cartón de gazpacho que era de leche'),
('La última aceituna y tres primos que no se hablan'),
('Un tren que se disculpa con un plato de lentejas'),
('El abono transporte de una paloma de Atocha'),
('Un Cercanías con opción de final alternativo'),
('Un apartamento sin ventanas anunciado como loft de interior'),
('Un piso de alquiler con frase de motivación en lugar de sofá'),
('La pulsera del todo incluido que sigue en junio'),
('Un roscón con el muñeco de un inspector de Hacienda'),
('Una procesión adelantando a un autobús turístico'),
('José Mota intentando renovar el DNI sin hacer imitaciones'),
('Un casting de Operación Triunfo en la carnicería del barrio'),
('El jefe final de la declaración de la renta'),
('Un código QR que lleva a otro código QR'),
('Media hora de silencio en el grupo familiar, un nuevo récord'),
('Una abuela que te guarda croquetas en una caja de ibuprofeno'),
('El ticket del bar con un precio emocional por la tapa'),
('Un cuñado que trae una presentación de PowerPoint a la barbacoa'),
('Una sombrilla heredada en régimen de custodia compartida'),
('Una charanga que ha pillado el último tren'),
('Un audio de tu padre diciendo «llámame» y colgando'),
('El concejal de Fiestas haciendo guardia junto a la ranura del futbolín'),
('La silla de plástico que nadie se atreve a tirar'),
('Un pollo asado que llega en procesión'),
('El canal de Twitch del señor que vigila las obras');

commit;
