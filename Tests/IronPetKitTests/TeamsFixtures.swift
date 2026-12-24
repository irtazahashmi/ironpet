// Window structures saved from a real three-person Teams call, reduced to the tiles and what leads to them, with invented names.
// Local user: Mara Lindqvist. Remote: Tomas Berg and Ines Duarte.
// One attribute per field: Role, Subrole, DOMClassList (only the speaking class is kept), Title, Position, Size, Value.
import Foundation
@testable import IronPetKit

enum TeamsFixtures {
    static let galleryTomas = """
=== window 0 title=Meeting frame=(819.0, 51.0, 1803.0, 1127.0) ===
Role=AXWindow | Subrole=AXStandardWindow | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
  Role=AXGroup | DOMClassList=fui-Flex | Title=Meeting with Mara Lindqvist - Web content | Position=(819,51) | Size=1803x1127
    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
          Role=AXScrollArea | Position=(819,51) | Size=1803x1127
            Role=AXWebArea | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
              Role=AXGroup | Subrole=AXWebApplication | Position=(819,51) | Size=1803x1127
                Role=AXGroup | Position=(819,51) | Size=1803x1127
                  Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                          Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                            Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                              Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                                Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXLandmarkMain | Title=Shared content view | Position=(822,182) | Size=1317x993
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                          Role=AXGroup | DOMClassList=fui-Flex | Position=(822,308) | Size=659x371
                                            Role=AXMenuItem | DOMClassList=fui-Flex | Title=Myself video, Mara Lindqvist, Unmuted, Has context menu | Position=(824,310) | Size=655x367
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(824,310) | Size=655x367
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(825,311) | Size=653x365
                                                  Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1060,402) | Size=183x183
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(832,644) | Size=147x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(832,644) | Size=147x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(832,644) | Size=147x25
                                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(838,644) | Size=18x24
                                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(859,648) | Size=114x16
                                                      Role=AXStaticText | Position=(859,648) | Size=114x16 | Value=Mara Lindqvist
                                              Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(824,310) | Size=655x367
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Ines Duarte (Guest), video is on, Context menu is available | Position=(1480,308) | Size=659x371
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(2138,320) | Size=1x0
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(1490,644) | Size=132x25
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(1490,644) | Size=132x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(1490,644) | Size=132x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1496,648) | Size=120x16
                                                    Role=AXStaticText | Position=(1496,648) | Size=120x16 | Value=Ines Duarte (Guest)
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1482,310) | Size=655x367
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Tomas Berg (Guest), Context menu is available | Position=(1151,678) | Size=659x371
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1153,680) | Size=655x367
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1163,1047) | Size=0x2
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(1161,1014) | Size=94x25
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(1161,1014) | Size=94x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(1161,1014) | Size=94x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1167,1018) | Size=82x16
                                                    Role=AXStaticText | Position=(1167,1018) | Size=82x16 | Value=Tomas Berg (Guest)
                                            Role=AXGroup | DOMClassList=fui-Flex vdi-frame-occlusion | Subrole=AXEmptyGroup | Position=(1153,680) | Size=655x367
"""

    static let galleryInes = """
=== window 0 title=Meeting frame=(819.0, 51.0, 1803.0, 1127.0) ===
Role=AXWindow | Subrole=AXStandardWindow | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
  Role=AXGroup | DOMClassList=fui-Flex | Title=Meeting with Mara Lindqvist - Web content | Position=(819,51) | Size=1803x1127
    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
          Role=AXScrollArea | Position=(819,51) | Size=1803x1127
            Role=AXWebArea | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
              Role=AXGroup | Subrole=AXWebApplication | Position=(819,51) | Size=1803x1127
                Role=AXGroup | Position=(819,51) | Size=1803x1127
                  Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                          Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                            Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                              Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                                Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXLandmarkMain | Title=Shared content view | Position=(822,182) | Size=1317x993
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                          Role=AXGroup | DOMClassList=fui-Flex | Position=(822,308) | Size=659x371
                                            Role=AXMenuItem | DOMClassList=fui-Flex | Title=Myself video, Mara Lindqvist, Unmuted, Has context menu | Position=(824,310) | Size=655x367
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(824,310) | Size=655x367
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(825,311) | Size=653x365
                                                  Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1060,402) | Size=183x183
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(832,644) | Size=147x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(832,644) | Size=147x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(832,644) | Size=147x25
                                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(838,644) | Size=18x24
                                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(859,648) | Size=114x16
                                                      Role=AXStaticText | Position=(859,648) | Size=114x16 | Value=Mara Lindqvist
                                              Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(824,310) | Size=655x367
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Ines Duarte (Guest), video is on, Context menu is available | Position=(1480,308) | Size=659x371
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(2138,320) | Size=1x0
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(1490,644) | Size=132x25
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(1490,644) | Size=132x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(1490,644) | Size=132x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1496,648) | Size=120x16
                                                    Role=AXStaticText | Position=(1496,648) | Size=120x16 | Value=Ines Duarte (Guest)
                                            Role=AXGroup | DOMClassList=fui-Flex vdi-frame-occlusion | Subrole=AXEmptyGroup | Position=(1482,310) | Size=655x367
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Tomas Berg (Guest), Context menu is available | Position=(1151,678) | Size=659x371
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1153,680) | Size=655x367
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1163,1047) | Size=0x2
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(1161,1014) | Size=94x25
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(1161,1014) | Size=94x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(1161,1014) | Size=94x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1167,1018) | Size=82x16
                                                    Role=AXStaticText | Position=(1167,1018) | Size=82x16 | Value=Tomas Berg (Guest)
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1153,680) | Size=655x367
"""

    static let galleryNobody = """
=== window 0 title=Meeting frame=(819.0, 51.0, 1803.0, 1127.0) ===
Role=AXWindow | Subrole=AXStandardWindow | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
  Role=AXGroup | DOMClassList=fui-Flex | Title=Meeting with Mara Lindqvist - Web content | Position=(819,51) | Size=1803x1127
    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
          Role=AXScrollArea | Position=(819,51) | Size=1803x1127
            Role=AXWebArea | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
              Role=AXGroup | Subrole=AXWebApplication | Position=(819,51) | Size=1803x1127
                Role=AXGroup | Position=(819,51) | Size=1803x1127
                  Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1803x999
                        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1803x999
                          Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1803x999
                            Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1803x999
                              Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1803x999
                                Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXLandmarkMain | Title=Shared content view | Position=(822,182) | Size=1797x993
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1797x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1797x993
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1797x993
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1797x993
                                          Role=AXGroup | DOMClassList=fui-Flex | Position=(837,182) | Size=884x497
                                            Role=AXMenuItem | DOMClassList=fui-Flex | Title=Myself video, Mara Lindqvist, Unmuted, Has context menu | Position=(839,184) | Size=880x493
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(839,184) | Size=880x493
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(840,185) | Size=878x491
                                                  Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1179,330) | Size=201x201
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(847,644) | Size=171x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(847,644) | Size=171x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(847,644) | Size=171x25
                                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(853,645) | Size=19x23
                                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(874,648) | Size=114x16
                                                      Role=AXStaticText | Position=(874,648) | Size=114x16 | Value=Mara Lindqvist
                                                    Role=AXPopUpButton | DOMClassList=fui-Flex | Title=More options | Position=(992,644) | Size=20x25
                                              Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(839,184) | Size=880x493
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Tomas Berg (Guest), video is on, Context menu is available | Position=(1720,182) | Size=884x497
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(2602,194) | Size=2x0
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(1730,644) | Size=94x25
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(1730,644) | Size=94x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(1730,644) | Size=94x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1736,648) | Size=82x16
                                                    Role=AXStaticText | Position=(1736,648) | Size=82x16 | Value=Tomas Berg (Guest)
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1722,184) | Size=880x493
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Mara Lindqvist, muted, Context menu is available | Position=(1279,678) | Size=883x497
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1281,680) | Size=879x493
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1291,1174) | Size=0x1
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(1289,1141) | Size=150x24
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(1289,1141) | Size=150x24
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(1289,1141) | Size=150x24
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1295,1145) | Size=114x15
                                                    Role=AXStaticText | Position=(1295,1145) | Size=114x15 | Value=Mara Lindqvist
"""

    static let speakerTomas = """
=== window 0 title=Meeting frame=(819.0, 51.0, 1803.0, 1127.0) ===
Role=AXWindow | Subrole=AXStandardWindow | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
  Role=AXGroup | DOMClassList=fui-Flex | Title=Meeting with Mara Lindqvist - Web content | Position=(819,51) | Size=1803x1127
    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
          Role=AXScrollArea | Position=(819,51) | Size=1803x1127
            Role=AXWebArea | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
              Role=AXGroup | Subrole=AXWebApplication | Position=(819,51) | Size=1803x1127
                Role=AXGroup | Position=(819,51) | Size=1803x1127
                  Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                          Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                            Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                              Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                                Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXLandmarkMain | Title=Shared content view | Position=(822,182) | Size=1317x993
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Ines Duarte (Guest), video is on, Context menu is available | Position=(822,375) | Size=1077x607
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(834,387) | Size=1065x595
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=132x25
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=132x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=132x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(838,951) | Size=120x16
                                                    Role=AXStaticText | Position=(838,951) | Size=120x16 | Value=Ines Duarte (Guest)
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(824,377) | Size=1073x603
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,182) | Size=240x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                          Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                            Role=AXMenuItem | DOMClassList=fui-Flex | Title=Tomas Berg (Guest), Context menu is available | Position=(1899,543) | Size=240x136
                                              Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1901,545) | Size=236x132
                                              Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1911,555) | Size=228x124
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(1901,673) | Size=236x4
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(1909,644) | Size=94x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1909,644) | Size=94x25
                                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1915,648) | Size=82x16
                                                      Role=AXStaticText | Position=(1915,648) | Size=82x16 | Value=Tomas Berg (Guest)
                                              Role=AXGroup | DOMClassList=fui-Flex vdi-frame-occlusion | Subrole=AXEmptyGroup | Position=(1901,545) | Size=236x132
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,678) | Size=240x136
                                      Role=AXImage | DOMClassList=fui-Flex | Title=Myself video, Mara Lindqvist, Unmuted, Has context menu | Position=(1901,680) | Size=236x132
"""

    static let speakerInes = """
=== window 0 title=Meeting frame=(819.0, 51.0, 1803.0, 1127.0) ===
Role=AXWindow | Subrole=AXStandardWindow | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
  Role=AXGroup | DOMClassList=fui-Flex | Title=Meeting with Mara Lindqvist - Web content | Position=(819,51) | Size=1803x1127
    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
          Role=AXScrollArea | Position=(819,51) | Size=1803x1127
            Role=AXWebArea | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
              Role=AXGroup | Subrole=AXWebApplication | Position=(819,51) | Size=1803x1127
                Role=AXGroup | Position=(819,51) | Size=1803x1127
                  Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                          Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                            Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                              Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                                Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXLandmarkMain | Title=Shared content view | Position=(822,182) | Size=1317x993
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Ines Duarte (Guest), video is on, Context menu is available | Position=(822,375) | Size=1077x607
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(834,387) | Size=1065x595
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=132x25
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=132x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=132x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(838,951) | Size=120x16
                                                    Role=AXStaticText | Position=(838,951) | Size=120x16 | Value=Ines Duarte (Guest)
                                            Role=AXGroup | DOMClassList=fui-Flex vdi-frame-occlusion | Subrole=AXEmptyGroup | Position=(824,377) | Size=1073x603
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,182) | Size=240x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                          Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                            Role=AXMenuItem | DOMClassList=fui-Flex | Title=Tomas Berg (Guest), Context menu is available | Position=(1899,543) | Size=240x136
                                              Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1901,545) | Size=236x132
                                              Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1911,555) | Size=228x124
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(1901,673) | Size=236x4
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(1909,644) | Size=94x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1909,644) | Size=94x25
                                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1915,648) | Size=82x16
                                                      Role=AXStaticText | Position=(1915,648) | Size=82x16 | Value=Tomas Berg (Guest)
                                              Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1901,545) | Size=236x132
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,678) | Size=240x136
                                      Role=AXImage | DOMClassList=fui-Flex | Title=Myself video, Mara Lindqvist, Unmuted, Has context menu | Position=(1901,680) | Size=236x132
"""

    static let speakerTwoMarked = """
=== window 0 title=Meeting frame=(819.0, 51.0, 1803.0, 1127.0) ===
Role=AXWindow | Subrole=AXStandardWindow | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
  Role=AXGroup | DOMClassList=fui-Flex | Title=Meeting with Mara Lindqvist - Web content | Position=(819,51) | Size=1803x1127
    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
          Role=AXScrollArea | Position=(819,51) | Size=1803x1127
            Role=AXWebArea | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
              Role=AXGroup | Subrole=AXWebApplication | Position=(819,51) | Size=1803x1127
                Role=AXGroup | Position=(819,51) | Size=1803x1127
                  Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                          Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                            Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                              Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                                Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXLandmarkMain | Title=Shared content view | Position=(822,182) | Size=1317x993
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Tomas Berg (Guest), Context menu is available | Position=(822,375) | Size=1077x607
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(824,377) | Size=1073x603
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(834,387) | Size=1065x595
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=118x25
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=118x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=118x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(838,951) | Size=82x16
                                                    Role=AXStaticText | Position=(838,951) | Size=82x16 | Value=Tomas Berg (Guest)
                                                  Role=AXPopUpButton | DOMClassList=fui-Flex | Title=More options | Position=(923,947) | Size=21x25
                                            Role=AXGroup | DOMClassList=fui-Flex vdi-frame-occlusion | Subrole=AXEmptyGroup | Position=(824,377) | Size=1073x603
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,182) | Size=240x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                          Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,543) | Size=240x136
                                            Role=AXMenuItem | DOMClassList=fui-Flex | Title=Ines Duarte (Guest), video is on, Context menu is available | Position=(1899,543) | Size=240x136
                                              Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(1911,555) | Size=228x124
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(1901,673) | Size=236x4
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(1909,644) | Size=132x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1909,644) | Size=132x25
                                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1915,648) | Size=120x16
                                                      Role=AXStaticText | Position=(1915,648) | Size=120x16 | Value=Ines Duarte (Guest)
                                              Role=AXGroup | DOMClassList=fui-Flex vdi-frame-occlusion | Subrole=AXEmptyGroup | Position=(1901,545) | Size=236x132
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,678) | Size=240x136
                                      Role=AXImage | DOMClassList=fui-Flex | Title=Myself video, Mara Lindqvist, Unmuted, Has context menu | Position=(1901,680) | Size=236x132
"""

    static let twoPersonTomas = """
=== window 0 title=Meeting frame=(819.0, 51.0, 1803.0, 1127.0) ===
Role=AXWindow | Subrole=AXStandardWindow | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
  Role=AXGroup | DOMClassList=fui-Flex | Title=Meeting with Mara Lindqvist - Web content | Position=(819,51) | Size=1803x1127
    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
          Role=AXScrollArea | Position=(819,51) | Size=1803x1127
            Role=AXWebArea | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
              Role=AXGroup | Subrole=AXWebApplication | Position=(819,51) | Size=1803x1127
                Role=AXGroup | Position=(819,51) | Size=1803x1127
                  Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                          Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                            Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                              Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                                Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXLandmarkMain | Title=Shared content view | Position=(822,182) | Size=1317x993
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1888,1032) | Size=246x138
                                      Role=AXImage | DOMClassList=fui-Flex | Title=Myself video, Mara Lindqvist, Unmuted, Has context menu | Position=(1890,1034) | Size=242x134
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1317x993
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Tomas Berg (Guest), Context menu is available | Position=(822,182) | Size=1317x993
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(834,194) | Size=1305x981
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(832,1141) | Size=94x24
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(832,1141) | Size=94x24
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(832,1141) | Size=94x24
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(838,1145) | Size=82x15
                                                    Role=AXStaticText | Position=(838,1145) | Size=82x15 | Value=Tomas Berg (Guest)
                                            Role=AXGroup | DOMClassList=fui-Flex vdi-frame-occlusion | Subrole=AXEmptyGroup | Position=(824,184) | Size=1313x989
"""

    static let twoPersonNobody = """
=== window 0 title=Meeting frame=(819.0, 51.0, 1803.0, 1127.0) ===
Role=AXWindow | Subrole=AXStandardWindow | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
  Role=AXGroup | DOMClassList=fui-Flex | Title=Meeting with Mara Lindqvist - Web content | Position=(819,51) | Size=1803x1127
    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
          Role=AXScrollArea | Position=(819,51) | Size=1803x1127
            Role=AXWebArea | Title=Meeting with Mara Lindqvist | Position=(819,51) | Size=1803x1127
              Role=AXGroup | Subrole=AXWebApplication | Position=(819,51) | Size=1803x1127
                Role=AXGroup | Position=(819,51) | Size=1803x1127
                  Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                    Role=AXGroup | DOMClassList=fui-Flex | Position=(819,51) | Size=1803x1127
                      Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                        Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                          Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                            Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                              Role=AXGroup | DOMClassList=fui-Flex | Position=(819,179) | Size=1323x999
                                Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXLandmarkMain | Title=Shared content view | Position=(822,182) | Size=1317x993
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                      Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                        Role=AXGroup | DOMClassList=fui-Flex | Position=(822,182) | Size=1077x993
                                          Role=AXMenuItem | DOMClassList=fui-Flex | Title=Ines Duarte (Guest), video is on, Context menu is available | Position=(822,375) | Size=1077x607
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(834,387) | Size=1065x595
                                            Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=132x25
                                              Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=132x25
                                                Role=AXGroup | DOMClassList=fui-Flex | Position=(832,947) | Size=132x25
                                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(838,951) | Size=120x16
                                                    Role=AXStaticText | Position=(838,951) | Size=120x16 | Value=Ines Duarte (Guest)
                                            Role=AXGroup | DOMClassList=fui-Flex | Subrole=AXEmptyGroup | Position=(824,377) | Size=1073x603
                                  Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,182) | Size=240x993
                                    Role=AXGroup | DOMClassList=fui-Flex | Position=(1899,678) | Size=240x136
                                      Role=AXImage | DOMClassList=fui-Flex | Title=Myself video, Mara Lindqvist, Unmuted, Has context menu | Position=(1901,680) | Size=236x132
"""


    /// Rebuilds the `CallNode` windows a read of the saved structure would give: titles on tiles and the self view, classes on
    /// groups, values on name labels, and no other text.
    static func windows(_ dump: String) -> [CallNode] {
        var roots: [CallNode] = []
        var stack: [(depth: Int, node: CallNode)] = []
        func close(to depth: Int) {
            while let last = stack.last, last.depth >= depth {
                stack.removeLast()
                if stack.isEmpty { roots.append(last.node) } else { stack[stack.count - 1].node.children.append(last.node) }
            }
        }
        for raw in dump.split(separator: "\n", omittingEmptySubsequences: true) {
            if raw.hasPrefix("=== window") { close(to: 0); continue }
            let indent = raw.prefix { $0 == " " }.count / 2
            var fields: [String: String] = [:]
            for part in raw.drop(while: { $0 == " " }).components(separatedBy: " | ") {
                guard let eq = part.firstIndex(of: "=") else { continue }
                fields[String(part[..<eq])] = String(part[part.index(after: eq)...])
            }
            var node = CallNode(role: fields["Role"].map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 } ?? "?",
                                title: fields["Title"], value: fields["Value"],
                                domClasses: fields["DOMClassList"].map { $0.split(separator: " ").map(String.init) } ?? [])
            if let position = fields["Position"]?.trimmingCharacters(in: CharacterSet(charactersIn: "()")).split(separator: ",").compactMap({ Double($0) }), position.count == 2 {
                node.x = position[0]; node.y = position[1]
            }
            if let size = fields["Size"]?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
                node.width = size[0]; node.height = size[1]
            }
            close(to: indent)
            stack.append((indent, node))
        }
        close(to: 0)
        return roots
    }
}
