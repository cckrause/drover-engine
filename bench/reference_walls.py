#!/usr/bin/env python3
"""Execute original wall setup/raster code in the isolated x86 reference arena.

Resource handles in this test arena are direct emulated pointers. Two tiny
emulated adapters implement lock/unlock; diagnostics use original00405e00.
All framebuffer, edge, portal and depth results are produced by OLWIN bytes.
"""
import argparse
import hashlib
import json
import struct
from functools import lru_cache
from pathlib import Path
from reference_renderer import Reference, EXECUTABLE_SHA256, bits

ADDRESSES = {"solid": 0x4b39b0, "open": 0x4baf80, "upper": 0x4b4ee0, "lower": 0x4b6ca0, "both": 0x4b89f0, "masked": 0x4b34d0}

def sha(data): return hashlib.sha256(data).hexdigest()

DATA = Path('inputs/OUTLAWS_CD1/OUTLAWS')

def set_data(path):
    global DATA
    if Path(path) != DATA:
        DATA = Path(path)
        lab.cache_clear()
        asset_texture.cache_clear()

@lru_cache
def lab(name):
    data=(DATA/name).read_bytes()
    count=struct.unpack_from('<I',data,8)[0];base=16+count*16;entries={}
    for i in range(count):
        name_offset,offset,size,_=struct.unpack_from('<IIII',data,16+i*16)
        name=data[base+name_offset:data.find(b'\0',base+name_offset)].decode().upper()
        entries[name]=data[offset:offset+size]
    return entries

def pcx(data):
    x0,y0,x1,y1=struct.unpack_from('<HHHH',data,4);width,height=x1-x0+1,y1-y0+1;raw=[];offset=128
    for _ in range(height):
        row=[]
        while len(row)<width:
            value=data[offset];offset+=1;count=1
            if value&192==192:count=value&63;value=data[offset];offset+=1
            row.extend([value]*min(count,width-len(row)))
        raw.extend(row)
    return width,height,bytes(raw)

@lru_cache
def asset_texture(name):
    width,height,raw=pcx(lab('OLTEX.LAB')[name])
    pixels=bytes(raw[y*width+x] for x in range(width) for y in range(height-1,-1,-1))
    last=max([i for i,value in enumerate(pixels) if value]+[0])//height;first=0
    for x in range(height):
        if any(pixels[y*height+x] for y in range(last)):first=x;break
    if first>0 or height-last!=1:
        pixels=b''.join(pixels[y*height+first:(y+1)*height] for y in range(last+1));width,height=last+1,height-first
    flags=(8 if 0 in pixels else 0)|(2 if not width&(width-1) else 0)|(4 if not height&(height-1) else 0)
    return width,height,flags,(height&-height).bit_length()-1,pixels

def put_texture(r, width, height, flags, shift, data):
    texture=r.allocate(0x20);pixels=r.allocate(len(data));r.cpu.mem_write(pixels,data)
    r.write(texture,'IIIIIII',pixels,width,height,0,len(data),shift,flags)
    return texture

def run_case(executable, kind, variant, lit, initial_depth_count=0, repeats=1,
             initial_edge_count=0, initial_window_count=0, initial_total_windows=1):
    r = Reference(executable)
    view = r.view(64, 48, position=(0, 0, 0), yaw=0)
    r.call(0x4bbec0, view)
    # Resource access adapters live only in the emulator's private arena.
    locks = r.allocate(16)
    r.cpu.mem_write(locks, bytes.fromhex('8b442404c3c3'))
    vt = r.allocate(0x80)
    r.write(vt + 100, 'II', locks, locks + 5)
    #0042d6b0 installs00405e00 at host+10. With diagnostic flags clear,
    #this original routine returns without logging or terminating rendering.
    r.write(vt + 0x10, 'I', 0x405e00)
    r.write(0x5bc314, 'I', 0)
    r.write(0x5bcf9c, 'I', vt)
    pixels = r.allocate(64*48)
    r.cpu.mem_write(pixels, bytes([197])*(64*48))
    r.write(view+4,'I',pixels)
    top_y, bottom_y = r.read(view+0x13c,'II')
    r.cpu.mem_write(top_y, struct.pack('<64i',*([-12345]*64)))
    r.cpu.mem_write(bottom_y, struct.pack('<64i',*([12345]*64)))
    clip_top = r.allocate(128); clip_bottom=r.allocate(128)
    r.cpu.mem_write(clip_bottom, struct.pack('<64h',*([47]*64)))
    for a,val in ((0x5b0a04,64),(0x50b940,0),(0x50b944,47),(0x50b948,0),(0x50b94c,47),(0x50b950,-1),(0x50b954,48),(0x50b958,0),(0x50b95c,63),(0x50b960,clip_top),(0x50b964,clip_bottom),(0x50b970,18),(0x50b974,15)):
        r.write(a,'I',val&0xffffffff)
    strips=r.allocate(64*30*12); furthest=r.allocate(128); counts=r.allocate(64); dynamic=r.allocate(128)
    r.write(view+0x160,'III',strips,furthest,counts)
    if initial_depth_count:
        for x in range(64):
            for i in range(initial_depth_count):
                r.cpu.mem_write(strips+(x*30+i)*12, struct.pack('<h2xIhh', -123, 0, -7, 12))
        r.cpu.mem_write(counts, bytes([initial_depth_count])*64)
        r.cpu.mem_write(furthest, struct.pack('<64h', *([-123]*64)))
        r.write(0x5bdc10, 'h', -123)
    r.write(0x50b934,'I',dynamic)
    edges=r.allocate(0x568*60); portals=r.allocate(0x468*60); pairs=r.allocate(60*8)
    r.write(0x5711ec,'I',edges+initial_edge_count*60)
    r.write(0x5711e0,'I',initial_edge_count)
    r.write(0x5711d8,'I',portals+initial_window_count*60)
    r.write(0x5711dc,'I',pairs+initial_window_count*8)
    r.write(0x560960,'I',initial_window_count)
    r.write(0x5711e4,'I',initial_total_windows)
    height=32 if variant=='generic_overlay' else 64
    texture_args=(64,height,14 if variant in ('transparent','blend','blend_absent') else 6,5 if height==32 else 6,bytes((i%64)*3+i//64 for i in range(64*height)))
    if variant=='asset':texture_args=asset_texture('GWFENCE1.PCX' if kind=='masked' else 'GWBRWN2.PCX')
    texture=put_texture(r,*texture_args)
    cmap=r.allocate(8192)
    cmap_data=pcx(lab('OUTLAWS.LAB')['HIDEOUT.PCX'])[2][:8192] if variant=='asset' else bytes((color+row*3)&255 for row in range(32) for color in range(256))
    r.cpu.mem_write(cmap,cmap_data)
    r.write(view+0x128,'I',cmap if lit else 0)
    sector=r.allocate(0xd0); neighbor=r.allocate(0xd0); second_neighbor=r.allocate(0xd0)
    upper,lower=10.,-5.
    if variant=='above':upper,lower=80.,60.
    elif variant=='below':upper,lower=-40.,-80.
    nupper=3. if kind in ('upper','both') else upper
    nlower=0. if kind in ('lower','both') else lower
    if variant.startswith('double_'):nupper,nlower=3.,2.
    r.write(sector+0x84,'ff',upper,lower);r.write(neighbor+0x84,'ff',nupper,nlower)
    r.write(second_neighbor+0x84,'ff',.25,-3.)
    slope_values=[]
    if variant.endswith('sloped'):
        for target,offset,nx,nz,c in ((sector,0x8c,.25,.125,upper),(sector,0x90,-.25,.125,lower),(neighbor,0x8c,.1,-.05,nupper),(neighbor,0x90,.05,.025,nlower),(second_neighbor,0x8c,.08,.03,.25),(second_neighbor,0x90,-.04,-.025,-3.)):
            slope=r.allocate(0x50);r.write(slope+0x14,'ff',nx,nz);r.write(slope+0x34,'f',c);r.write(target+offset,'I',slope)
            r.write(target+0xc8,'I',r.read(target+0xc8,'I')[0] | (0x80000000 if offset==0x8c else 0x40000000))
            slope_values.append([nx,nz,c])
    wall=r.allocate(0xa8)
    overlay_height=128 if variant=='overlay_sloped' else 16
    overlay=put_texture(r,16,overlay_height,14,7 if overlay_height==128 else 4,bytes((i*13)&255 for i in range(16*overlay_height))) if 'overlay' in variant else 0
    r.write(wall+0x10,'IIII',texture,texture,texture,overlay)
    r.write(wall+0x20,'ffffff',1.25,2.75,3.125,0.,4.5,5.75)
    r.write(wall+0x38,'f',6.125)
    if overlay:r.write(wall+0x2c,'f',25.);r.write(wall+0x3c,'f',-6.25)
    r.write(wall+0x44,'f',120.)
    r.write(wall+0x5c,'i',-2)
    r.write(wall+0x60,'I',neighbor)
    r.write(wall+0x68,'I',second_neighbor)
    r.write(wall+0x7c,'I',sector)
    render_flags={'solid':0,'open':0,'upper':1,'lower':2,'both':3,'masked':0}[kind]
    if variant.startswith('double_'):render_flags=4 if variant.startswith('double_upper') else 12
    r.write(wall+0x70,'I',render_flags)
    wall_flags=4 if variant=='flipped' else 2 if variant=='overlay_unlit' else 0x20 if variant in ('blend','blend_absent') else 0
    r.write(wall+0x80,'I',wall_flags)
    if variant.endswith('sky'):r.write(sector+0xc8,'I',3);r.write(neighbor+0xc8,'I',12);r.write(second_neighbor+0xc8,'I',12)
    if variant=='blend':
        blend=r.allocate(17*256);r.cpu.mem_write(blend,bytes((row*7+color*3)&255 for row in range(17) for color in range(256)))
        r.write(view+0x124,'I',blend);r.write(view+0x130,'I',blend)
    pbits=r.project(view,(-4.25,4.75),(20.125,30.5),35.5)
    if variant=='clipped':pbits[7]+=2;pbits[8]-=3
    projected=r.allocate(68);r.write(projected,'17I',wall,*pbits)
    for _ in range(repeats):
        if kind=='masked':
            edge=r.allocate(60);r.write(edge+4,'f',-3.25);r.write(edge+0xc,'f',.25);r.write(edge+0x18,'f',49.75);r.write(edge+0x20,'f',-.125)
            r.write(edge+0x2c,'ii',pbits[8]-pbits[7]+1,pbits[7]);r.call(ADDRESSES[kind],view,projected,edge)
        else:
            try:r.call(ADDRESSES[kind],view,projected,int(variant=='dynamic'))
            except Exception as error:raise RuntimeError(f'{kind} {variant} lit={lit}') from error
    edge_count=r.read(0x5711e0,'I')[0];window_count=r.read(0x560960,'I')[0]
    # Normalize runtime sector pointer in depth strips for a portable digest.
    strip_data=bytearray(r.cpu.mem_read(strips,64*30*12))
    for x,count in enumerate(r.cpu.mem_read(counts,64)):
        for i in range(count):struct.pack_into('<I',strip_data,(x*30+i)*12+4,0)
    chosen=[0,3,2,3] if render_flags==4 else [3,1,4,5] if render_flags==12 else [0,1,2,3]
    all_heights=[upper,lower,nupper,nlower,.25,-3.]
    return {'kind':kind,'variant':variant,'lit':lit,'initial_depth_count':initial_depth_count,'repeats':repeats,
        'initial_edge_count':initial_edge_count,'initial_window_count':initial_window_count,'initial_total_windows':initial_total_windows,
        'heights':[all_heights[i] for i in chosen],'floor_base':lower,'render_flags':render_flags,'slopes':[slope_values[i] for i in chosen] if slope_values else [],'projection':pbits,
        'pixels':sha(r.cpu.mem_read(pixels,64*48)), 'top_y':sha(r.cpu.mem_read(top_y,256)), 'bottom_y':sha(r.cpu.mem_read(bottom_y,256)),
        'edges':sha(r.cpu.mem_read(edges,edge_count*60)),'edge_count':edge_count,'window_count':window_count,'total_windows':r.read(0x5711e4,'I')[0],
        'windows':sha(r.cpu.mem_read(portals,window_count*60)), 'limits':list(r.read(0x50b950,'ii')),
        'depth_counts':sha(r.cpu.mem_read(counts,64)), 'dynamic_depth':sha(r.cpu.mem_read(dynamic,128)), 'strips':sha(strip_data),
        'furthest':sha(r.cpu.mem_read(furthest,128)), 'maximum':r.read(0x5bdc10,'h')[0]}

def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--exe',default='inputs/OUTLAWS_CD1/OUTLAWS/OLWIN.EXE');p.add_argument('--output',default='testdata/walls-reference.json');args=p.parse_args()
    variants=('flat','sloped','above','below','clipped','flipped','dynamic','overlay','overlay_unlit','overlay_sloped','generic_overlay','sky','asset')
    cases=[run_case(args.exe,kind,variant,lit) for kind in ADDRESSES for variant in (('flat','transparent','blend','blend_absent','clipped','flipped','asset') if kind=='masked' else variants) for lit in (False,True)]
    cases.extend(run_case(args.exe,kind,variant,lit) for kind in ('open','upper','lower','both') for variant in ('double_upper','double_lower','double_upper_sloped','double_lower_sloped','double_upper_sky','double_lower_sky') for lit in (False,True))
    #004b39b0/004baf80 and the upper/lower variants retain the first thirty
    #strips. Exercise the last insertion, a prefilled column, and a second
    #wall draw after the last insertion, including all later raster work.
    cases.extend(run_case(args.exe,kind,'flat',False,count,repeats)
                 for kind in ('solid','open','upper','lower','both')
                 for count,repeats in ((29,1),(30,1),(29,2)))
    #004a00b0 and004a02c0 return without adding entries at their native
    #edge/shared-window/local-window limits. Keep drawing after each return.
    cases.extend(run_case(args.exe,'open','flat',False,repeats=repeats,
                          initial_edge_count=edges,initial_window_count=windows,
                          initial_total_windows=total)
                 for edges,windows,total,repeats in (
                     (1383,0,1,1),(1384,0,1,1),(1383,0,1,2),
                     (0,0,1127,1),(0,0,1128,1),(0,0,1127,2),
                     (0,59,60,1),(0,60,61,1),(0,59,60,2),(0,60,1128,1)))
    output={'executable_sha256':EXECUTABLE_SHA256,'cases':cases};Path(args.output).write_text(json.dumps(output,indent=2)+'\n')
    print(f'Wrote {len(cases)} original x86 wall results to {args.output}')
if __name__=='__main__':main()
