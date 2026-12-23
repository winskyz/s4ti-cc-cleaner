#!/usr/bin/env python3
"""Pure regression checks for the backend ownership classification contract."""
from pathlib import Path

def classify(packages, target_ids):
    targets=set(target_ids); remaining=set().union(*(set(p['positive_trays']) for p in packages))-targets
    # remaining uses all known ids minus targets rather than observed positives; pass explicit universe for real tests.
    return remaining

def classify_with_universe(packages,target_ids,all_ids):
    targets=set(target_ids); remaining=set(all_ids)-targets; out=[]
    for p in packages:
        direct=set(p['direct_owners']); positive=set(p['positive_trays'])
        if not (direct & targets):
            if positive & targets: cls='dependency_only_not_directly_owned'
            else: continue
        elif (positive & remaining) or (direct & remaining): cls='shared_with_remaining_trays'
        elif any(x in p['name'].lower() for x in ('donotdelete','globaltuning')): cls='manual_retain_global_warning'
        else: cls='exclusive_to_target_group'
        out.append((p['name'],cls))
    return dict(out)

all_ids={'A','B','C','R1','R2'}
packages=[
 {'name':'shared_direct.package','positive_trays':['A','R1'],'direct_owners':['A','R1']},
 {'name':'shared_only_dependency_other.package','positive_trays':['A','R2'],'direct_owners':['A']},
 {'name':'group_only.package','positive_trays':['A','B'],'direct_owners':['A','B']},
 {'name':'single_exclusive.package','positive_trays':['C'],'direct_owners':['C']},
 {'name':'ownerless_dep.package','positive_trays':['A','R2'],'direct_owners':[]},
 {'name':'gameplay_(DoNotDelete).package','positive_trays':['C'],'direct_owners':['C']},
]
expected={'shared_direct.package':'shared_with_remaining_trays','shared_only_dependency_other.package':'shared_with_remaining_trays','group_only.package':'exclusive_to_target_group','single_exclusive.package':'exclusive_to_target_group','ownerless_dep.package':'dependency_only_not_directly_owned','gameplay_(DoNotDelete).package':'manual_retain_global_warning'}
actual=classify_with_universe(packages,['A','B','C'],all_ids)
assert actual==expected,(actual,expected)
print('PASS ownership policy: group-internal sharing, shared dependency retain, direct exclusive, ownerless dependency, manual warning')