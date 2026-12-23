"""Exercise only synthetic review forms, including the Python graders' public interfaces."""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from Cos.grading import partition
from Faces.grading import score
from Pose.grading import validate
from Search.grading import report
from launch import finalize


def check(root):
    def read(name):
        return json.loads((root / (name + '.json')).read_text())

    submitted = read('review-filled')
    trial = dict(snapshot='one', gallery={'1.jpg': {}, '2.jpg': {}}, queries=[
        dict(id='s', text='草地', kind='regular'), dict(id='c', text='草地与河流', kind='complex'),
        dict(id='r', text='相似', kind='reference', reference='1.jpg')])
    trial['exact'] = trial['candidate'] = dict(hits={'s': ['1.jpg'], 'r': ['2.jpg'], 'c': []}, hotP95Ms=1)
    quality = report(trial, submitted)['exact']['quality']
    assert quality['regular']['relevant'] == [1, 10]
    assert quality['reference']['unknown'] == [1, 1]

    rows = [dict(path='1.jpg', session='1', split='tune')]
    features = {'1.jpg': [dict(box=[.1, .2, .3, .4])]}
    assert score(rows, features, read('filled'), {})['reviewed'] == [1, 1]
    gallery, queries = partition(rows, [], read('filled-C'))
    assert gallery[0]['costume'] is None and not queries
    validate(read('filled-D')['photos']['1.jpg'], [960, 640])

    finalize(root, 'D', None, False)
    assert read('final-D')['splitVerified'] and not read('filled-D')['splitVerified']
    try:
        finalize(root, 'D', None, False)
    except FileExistsError:
        pass
    else:
        raise AssertionError('Overwrote a final review')


with tempfile.TemporaryDirectory() as folder:
    subprocess.run([sys.argv[1], folder], check=True)
    check(Path(folder) / "forms")
    print('Local review tests passed')
