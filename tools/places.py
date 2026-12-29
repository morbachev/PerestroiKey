"""Build PerestroiKey's static dictionary from the pinned azooKey tree and Japan Post."""
import argparse
import csv
from collections import defaultdict
import hashlib
import io
import json
from pathlib import Path
import re
import shutil
import struct
import tempfile
import zipfile

SIZE = 2048
RESOURCE = Path(__file__).resolve().parents[1] / 'Core/Sources/Core/PlaceDictionary'


def check(ok, label):
    if not ok:
        raise ValueError(label)


def places(source):
    pairs = set()
    with zipfile.ZipFile(source) as archive, archive.open('utf_ken_all.csv') as stream:
        for row in csv.reader(io.TextIOWrapper(stream, encoding='utf-8-sig')):
            check(len(row) == 15, 'Expected 15 columns')
            for i in (3, 4, 5):
                ruby, word = row[i], row[i+3]
                if not word or any(x in word for x in ('以下に掲載', '一円', '番地がくる場合', '次のビルを除く', 'その他')):
                    continue
                # Only strip a paired suffix. Never guess the reading of a subarea.
                if '（' in word and '（' in ruby:
                    word, ruby = word.split('（')[0], ruby.split('（')[0]
                if not re.fullmatch('[ァ-ヴー]+', ruby) or not re.fullmatch('[一-龯々ヶヵぁ-ゖァ-ヶー]+', word):
                    continue
                if len(ruby) >= 2 and ruby != word:
                    pairs.add((ruby, word))
    check(('トリシマ', '酉島') in pairs and len(pairs)>50000, 'Expected nationwide Japan Post CSV')
    return pairs


def read(root):
    for file in sorted(root.glob('*.loudstxt3')):
        data = file.read_bytes()
        count, = struct.unpack_from('<H', data)
        offsets = (*struct.unpack_from('<%dI' % count, data, 2), len(data))
        for a, b in zip(offsets, offsets[1:]):
            if a == b:
                continue
            n, = struct.unpack_from('<H', data, a)
            if n:
                ruby, *words = data[a+2+10*n:b].decode().split('\t')
                check(len(words) == n, file)
                yield ruby, [(w or ruby, data[a+2+10*k:a+12+10*k]) for k,w in enumerate(words)]


def encode(ruby, rows):
    text = '\t'.join([ruby]+['' if w == ruby else w for w,_ in rows])
    return struct.pack('<H',len(rows)) + b''.join(meta for _,meta in rows) + text.encode()


def write_group(root, key, entries, ids):
    # DictionaryBuilder.shardShift=11. LOUDS nodes are numbered breadth first.
    trie = {}
    for ruby in entries:
        node = trie
        for c in ruby:
            node = node.setdefault(ids[c], {})
    chars = bytearray([0,0])
    bits = bytearray(b'10')
    payload = [b'\0\0'] * 2
    queue = [('',trie)]
    symbols = list(ids)
    for prefix, node in queue:
        bits.extend(b'1'*len(node)+b'0')
        for code, child in sorted(node.items()):
            chars.append(code)
            ruby = prefix + symbols[code]
            queue.append((ruby,child))
            payload.append(encode(ruby,entries[ruby]) if ruby in entries else b'\0\0')
    bits.extend(b'1'*(-len(bits)%64))
    (root/(key+'.louds')).write_bytes(b''.join(struct.pack('<Q',int(bits[i:i+64],2)) for i in range(0,len(bits),64)))
    (root/(key+'.loudschars2')).write_bytes(chars)
    for start in range(0,len(payload),SIZE):
        block = payload[start:start+SIZE]
        block += [b'\0\0']*(SIZE-len(block))
        offsets = []
        pos = 2+4*SIZE
        for item in block:
            offsets.append(pos)
            pos += len(item)
        (root/(key+str(start//SIZE)+'.loudstxt3')).write_bytes(
            struct.pack('<H2048I', SIZE,*offsets)+b''.join(block))


def build(base, source, dest):
    folder = dest/'louds'
    shutil.copytree(base, dest)
    ids = {c:i for i,c in enumerate((folder/'charID.chid').read_text())}
    groups = defaultdict(dict)
    pairs = places(source)
    missing = pairs.copy()
    total = 0
    for ruby, rows in read(folder):
        total += len(rows)
        missing.difference_update((ruby,w) for w,_ in rows)
        groups[ruby[0]].setdefault(ruby,[]).extend(rows)
    check(total==750913, 'Unexpected base dictionary')
    changed = set()
    for ruby, word in sorted(missing):
        check(all(c in ids for c in ruby), ruby)
        # CID 地名一般 and semantic class as used by 鳥島. Penalize short homophones.
        score = -14 if len(ruby)<=3 else -12
        groups[ruby[0]].setdefault(ruby,[]).append((word,struct.pack('<HHHf',1293,1293,410,score)))
        changed.add(ruby[0])
    for first in sorted(changed):
        key = '[%04X]' % ord(first)
        for f in folder.iterdir():
            if f.name.startswith(key) and f.suffix == '.loudstxt3':
                f.unlink()
        write_group(folder,key,groups[first],ids)
    remaining = total+len(missing)
    for ruby, rows in read(folder):
        check(rows==groups[ruby[0]][ruby], ruby)
        remaining -= len(rows)
    check(remaining==0,'row count mismatch')
    shutil.copyfile(base.parent/'LICENSE',dest/'LICENSE')
    (dest/'NOTICE.txt').write_text('PerestroiKey: modified azooKey_dictionary_storage b96b78357d5697eea1809850aad0a8032995aa65\nhttps://github.com/ensan-hcl/azooKey_dictionary_storage\nAdded place names from Japan Post utf_ken_all.csv\nhttps://www.post.japanpost.jp/service/search/zipcode/download/utf-zip.html\n')
    report = dict(base=total, eligible=len(pairs), existing=len(pairs)-len(missing), added=len(missing),
                  total=total+len(missing), zip_sha256=hashlib.sha256(source.read_bytes()).hexdigest())
    print(report)
    (dest/'stats.json').write_text(json.dumps(report,indent=2)+'\n')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('dictionary',type=Path)
    parser.add_argument('csv_zip',type=Path)
    parser.add_argument('output',type=Path,nargs='?',default=RESOURCE)
    args = parser.parse_args()
    check(not args.output.exists(),'Use a fresh output directory')
    with tempfile.TemporaryDirectory(dir=args.output.parent) as temp:
        target = Path(temp)/'dict'
        build(args.dictionary,args.csv_zip,target)
        target.rename(args.output)
