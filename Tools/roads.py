"""Compile a private-use ODbL Delhi NCR graph. Run with pyosmium on Geofabrik India northern and central zone extracts."""
import sys,osmium as osm,math,struct,json
from pathlib import Path
from collections import defaultdict
out=Path(sys.argv[1])
speeds=dict(primary=38,secondary=32,tertiary=28,residential=18,unclassified=22,service=10,living_street=9,trunk=42,primary_link=24,trunk_link=25,secondary_link=22,tertiary_link=18)
ways={}
signals=set()
blocked=set()
positions={}
pois={}
restrictions=[]
for source in sys.argv[2:]:
    print(source,flush=True)
    for n in osm.FileProcessor(source,osm.osm.NODE).with_filter(osm.filter.KeyFilter('highway','barrier','place','amenity','tourism','railway','shop','leisure')):
        if not (28.22<n.location.lat<28.95 and 76.77<n.location.lon<77.72): continue
        t=n.tags
        if t.get('highway')=='traffic_signals' and t.get('traffic_signals')!='blink_mode': signals.add(n.id)
        if t.get('barrier') in ['bollard','block','cycle_barrier','gate','lift_gate','wall','jersey_barrier','chain','bus_trap','swing_gate'] and t.get('motorcycle',t.get('motor_vehicle',t.get('access'))) not in ('yes','permissive'): blocked.add(n.id)
        name=t.get('name:en',t.get('name'))
        if name and any(k in t for k in ['place','amenity','tourism','railway','shop','leisure']):
            pois[name,round(n.location.lat,5),round(n.location.lon,5)]=1
    for w in osm.FileProcessor(source,osm.osm.NODE|osm.osm.WAY).with_locations('flex_mem').with_filter(osm.filter.KeyFilter('highway')):
        if not w.is_way() or len(w.nodes)<2 or not w.nodes[0].location.valid(): continue
        a=w.nodes[0].location
        if not (28.21<a.lat<28.96 and 76.76<a.lon<77.73):continue
        t=w.tags
        road=t.get('highway')
        if road not in speeds or t.get('area')=='yes' or t.get('construction') or t.get('access:conditional') or t.get('motorcycle:conditional'):continue
        if t.get('motorcycle',t.get('motor_vehicle',t.get('vehicle',t.get('access','yes')))) not in ('yes','permissive','designated','official'):continue
        name=t.get('name:en',t.get('name',t.get('ref','')))
        if t.get('motorroad')=='yes' or 'expressway' in name.lower() or t.get('service') in ('driveway','parking_aisle','emergency_access'):continue
        if any(not x.location.valid() for x in w.nodes): continue
        if any(x.ref in blocked for x in w.nodes):continue
        one=t.get('oneway:motorcycle',t.get('oneway','yes' if t.get('junction')=='roundabout' else 'no'))
        if one not in ['yes','1','true','-1','no','0','false']:continue
        coords=[]
        for x in w.nodes:
            positions[x.ref]=(round(x.location.lat*1e6),round(x.location.lon*1e6))
            coords.append(x.ref)
        if one=='-1':coords.reverse()
        ways[w.id]=(coords,one in ('no','0','false'),name,speeds[road],t.get('junction')=='roundabout')
    for r in osm.FileProcessor(source,osm.osm.RELATION).with_filter(osm.filter.TagFilter(('type','restriction'))):
        if 'motorcycle' in r.tags.get('except',''): continue
        kind=r.tags.get('restriction:motorcycle',r.tags.get('restriction',''))
        f=[m.ref for m in r.members if m.role=='from' and m.type=='w']
        v=[m.ref for m in r.members if m.role=='via']
        to=[m.ref for m in r.members if m.role=='to' and m.type=='w']
        if any(x in ways for x in f) and v and to: restrictions.append((kind,f,v,to))
    print(len(positions),len(ways),len(restrictions),len(pois),flush=True)
ids={k:i for i,k in enumerate(positions)}
names={'':0}
arcs=defaultdict(list)
for wid,(nodes,both,name,speed,circle) in ways.items():
    label=names.setdefault(name,len(names))
    for a,b in zip(nodes,nodes[1:]):
        if a==b:continue
        arcs[a].append((b,label,speed,circle,wid))
        if both:arcs[b].append((a,label,speed,circle,wid))
bans=set()
for kind,fr,via,to in restrictions:
    if via[0] not in ids:continue
    pivot=via[0]
    for w in fr:
        if w not in ways:continue
        ns=ways[w][0]
        if pivot not in ns:continue
        i=ns.index(pivot)
        for prev in (ns[max(0,i-1)],ns[min(len(ns)-1,i+1)]):
            if prev==pivot:continue
            for b,_,_,_,wid in arcs[pivot]:
                if (kind.startswith('only_') and wid not in to) or (kind.startswith('no_') and wid in to and (kind!='no_u_turn' or prev==b)):
                    bans.add((ids[prev],ids[pivot],ids[b]))
with out.open('wb') as fp:
    def pack(fmt,*values):fp.write(struct.pack('<'+fmt,*values))
    pack('4sIII',b'NCR1',len(ids),sum(map(len,arcs.values())),len(bans))
    ix=0
    for k,(lat,lon) in positions.items():
        pack('iiI',lat,lon,ix|(0x80000000 if k in signals else 0))
        ix+=len(arcs.get(k,()))
    for k in positions:
        for b,label,speed,circle,_ in arcs.get(k,()):
            pack('II',ids[b],label|(speed<<24)|(0x80000000 if circle else 0))
    for row in sorted(bans):pack('III',*row)
    fp.write(json.dumps(list(names),ensure_ascii=False).encode())
out.with_suffix('.json').write_text(json.dumps(list(pois),ensure_ascii=False,separators=(',',':')),encoding='utf8')
print('signals on roads:',len(set(ids)&signals),'edges',ix,'bans',len(bans),'bytes',out.stat().st_size)
