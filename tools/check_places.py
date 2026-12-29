"""Independent index traversal. Check each LOUDS node against its stored reading."""
from pathlib import Path
import struct
from places import RESOURCE, check, read, places
import sys


def traverse(root):
    symbols = (root/'charID.chid').read_text()
    for file in root.glob('*.louds'):
        key = file.stem
        if not (0x30A1 <= int(key[1:-1],16) <= 0x30F4):
            continue
        chars = file.with_suffix('.loudschars2').read_bytes()
        bits = ''.join(format(n,'064b') for n, in struct.iter_unpack('<Q',file.read_bytes()))
        paths = ['', '']
        pos = 2
        data = None
        for index in range(1,len(chars)):
            end = bits.index('0',pos)
            for _ in range(end-pos):
                paths.append(paths[index]+symbols[chars[len(paths)]])
            pos = end+1
            shard, slot = divmod(index,2048)
            if index==1 or not slot:
                path = root/(key+str(shard)+'.loudstxt3')
                data = path.read_bytes() if path.exists() else None
            if not data:
                continue
            n, = struct.unpack_from('<H',data)
            if slot>=n:
                continue
            start, = struct.unpack_from('<I',data,2+slot*4)
            count, = struct.unpack_from('<H',data,start)
            if count:
                ruby = data[start+2+count*10:data.index(b'\t',start+2+count*10)].decode()
                check(paths[index]==ruby,(key,index,ruby,paths[index]))
                yield ruby
        check(len(paths)==len(chars),key)


def verify():
    root = RESOURCE/'louds'
    indexed = set(traverse(root))
    expected = places(Path(sys.argv[1]))
    count = 0
    for ruby, rows in read(root):
        count += len(rows)
        if ruby in indexed:
            expected.difference_update((ruby,word) for word,_ in rows)
    check(not expected, sorted(expected)[:10])
    print('PASS indexed nationwide readings, rows:',count)


if __name__ == '__main__':
    verify()
