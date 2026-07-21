# Glossary and naming rules

Use standard Minecraft names where possible. Define any project-specific shorthand the first time it appears, and prefer a plain sentence over a new label.

## Evidence terms

**Fast model**  
A cheaper implementation with explicit assumptions. It may be exact under those assumptions and still disagree with a stronger terrain/world model.

**Official-JAR local reference**  
A checker that invokes implementation code from the pinned official server JAR to generate specified local stages. It is not automatically a complete vanilla saved-world result.

**Complete generated-world inspection**  
Generate chunks under a documented full procedure, save them, and inspect final blocks/region data. This is stronger than the local reference but remains tied to that generation procedure.

**Ground truth**  
Avoid this phrase unless the evidence truly settles the user's target. Name the actual reference instead.

## Classification terms

**True positive (TP)**  
Fast checker says yes and the stated reference says yes.

**False positive (FP)**  
Fast checker says yes and the reference says no.

**False negative (FN)**  
Fast checker says no and the reference says yes.

**True negative (TN)**  
Both say no.

**Recall**  
`TP / (TP + FN)`: among reference positives, the fraction the fast checker retained.

**Precision**  
`TP / (TP + FP)`: among fast positives, the fraction the reference retained.

## World-generation terms

**Source chunk**  
The chunk whose decoration execution initiates a feature attempt. A feature can write beyond it.

**Target window**  
The coordinate region in which the user wants a match, using a documented shape and boundary rule.

**Halo**  
Extra source chunks outside the target window that must be considered because features or interference can cross the boundary.

**Anchor / replay order**  
A deterministic reference point and ordering rule chosen when shared feature writes must be replayed. It is a model choice unless it reproduces a documented real generation order.

**Source-chunk coordinate supplied by the caller**  
Prefer this plain wording to unexplained shorthand such as “source hint.” It lets a later stage avoid relocating the attempt.

**Caller knows only that an attempt exists**  
A boolean fact without source coordinates. It usually does not eliminate the later location scan.

**Synthetic terrain**  
An explicit fixture such as flat snow at Y=64. Its Y values are model values, not approximate vanilla heights.

