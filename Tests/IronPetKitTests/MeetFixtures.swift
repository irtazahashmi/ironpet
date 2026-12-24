// Page structures saved from a real Google Meet call in Chrome (English UI), reduced to the tiles and what leads to them, with invented names.
// Local user: Mara Lindqvist. Remote: Ines Duarte and Tomas Berg.
// One attribute per field: Role, Subrole, DOMClassList, Title, Position, Size, Value. Only tile buttons and name labels are kept.
import Foundation
@testable import IronPetKit

enum MeetFixtures {
    /// Grid of three, titles on every tile (pointer over the page), the first remote person marked.
    static let gridInesMarked = """
=== window 0 ===
Role=AXWebArea | Title=Meet - abc-defg-hij | Position=(0,118) | Size=3440x1322
  Role=AXGroup | DOMClassList=tQj5Y ghyPEc IqBfM ecJEib EWZcud P9KVBf EIlDfe cjGgHb d8Etdd LcUz9d J0p3ve | Position=(0,118) | Size=3440x1322
    Role=AXGroup | DOMClassList=SSPGKf YHkHFb | Position=(0,118) | Size=3440x1322
      Role=AXGroup | DOMClassList=T4LgNb | Position=(0,118) | Size=3440x1322
        Role=AXGroup | DOMClassList=kFwPee | Position=(0,118) | Size=3440x1322
          Role=AXGroup | DOMClassList=cNfpK | Position=(0,118) | Size=3440x1322
            Role=AXGroup | DOMClassList=TQ3aBb | Position=(0,118) | Size=3440x1322
              Role=AXGroup | Subrole=AXLandmarkMain | DOMClassList=axUSnc P9KVBf | Position=(16,182) | Size=3032x1170
                Role=AXGroup | DOMClassList=dkjMxf i8wGAe kssMZb iPFm3e MVbbRb tSl2vc | Position=(17,249) | Size=583x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(17,249) | Size=583x1036
                    Role=AXGroup | Position=(17,249) | Size=583x1037
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=tC2Wod ACcyyc iPFm3e fdKMD kssMZb v5h6Xc | Position=(17,249) | Size=583x1036
                      Role=AXGroup | DOMClassList=tTdl5d MSqqjf | Position=(17,249) | Size=583x1036
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(242,745) | Size=45x44
                          Role=AXGroup | Position=(242,745) | Size=45x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=Pin Ines Duarte to your main screen | Position=(242,745) | Size=45x44
                        Role=AXGroup | DOMClassList=T7uFbc pfTHwd | Position=(286,745) | Size=45x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme lNa2Nc EXoIMe | Title=Mute Ines Duarte's microphone | Position=(286,745) | Size=45x44
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(330,745) | Size=45x44
                          Role=AXGroup | Position=(330,745) | Size=45x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=More options for Ines Duarte | Position=(330,745) | Size=45x44
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(17,1241) | Size=583x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(25,1241) | Size=131x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(33,1247) | Size=115x25
                            Role=AXGroup | Position=(33,1247) | Size=115x25
                              Role=AXStaticText | Position=(33,1249) | Size=115x21 | Value=Ines Duarte
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=lH9pqf atLQQ iPFm3e kssMZb | Position=(562,259) | Size=28x28
                Role=AXGroup | DOMClassList=dkjMxf iPFm3e MVbbRb tSl2vc | Position=(612,249) | Size=582x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(612,249) | Size=582x1036
                    Role=AXGroup | Position=(612,249) | Size=582x1037
                      Role=AXGroup | DOMClassList=tTdl5d MSqqjf | Position=(612,249) | Size=582x1036
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(837,745) | Size=44x44
                          Role=AXGroup | Position=(837,745) | Size=44x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=Pin Tomas Berg to your main screen | Position=(837,745) | Size=44x44
                        Role=AXGroup | DOMClassList=T7uFbc pfTHwd | Position=(881,745) | Size=44x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme lNa2Nc EXoIMe | Title=Mute Tomas Berg's microphone | Position=(881,745) | Size=44x44
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(925,745) | Size=44x44
                          Role=AXGroup | Position=(925,745) | Size=44x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=More options for Tomas Berg | Position=(925,745) | Size=44x44
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(612,1241) | Size=582x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(620,1241) | Size=63x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(628,1247) | Size=47x25
                            Role=AXGroup | Position=(628,1247) | Size=47x25
                              Role=AXStaticText | Position=(628,1249) | Size=47x21 | Value=Tomas Berg
                Role=AXGroup | DOMClassList=dkjMxf iPFm3e MVbbRb tSl2vc | Position=(1206,249) | Size=1842x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(1206,249) | Size=1842x1036
                    Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=koV58 Zi94Db S7urwe | Position=(1206,249) | Size=1842x1036
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=LBDzPb | Position=(1206,249) | Size=1842x1036
                        Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=p2hjYe TPpRNe | Position=(1206,249) | Size=1842x1036
                          Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=Gv1mTb-aTv5jf Gv1mTb-PVLJEc | Position=(1206,249) | Size=1842x1036
                    Role=AXGroup | Position=(1206,249) | Size=1842x1037
                      Role=AXGroup | DOMClassList=tTdl5d MSqqjf | Position=(1206,249) | Size=1842x1036
                        Role=AXGroup | Position=(2061,745) | Size=44x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme EXoIMe | Title=Reframe | Position=(2061,745) | Size=44x44
                        Role=AXGroup | Position=(2105,745) | Size=44x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme EXoIMe | Title=Backgrounds and effects | Position=(2105,745) | Size=44x44
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(2149,745) | Size=44x44
                          Role=AXGroup | Position=(2149,745) | Size=44x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=More options for Mara Lindqvist | Position=(2149,745) | Size=44x44
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(1206,1241) | Size=1842x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(1214,1241) | Size=166x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(1222,1247) | Size=150x25
                            Role=AXGroup | Position=(1222,1247) | Size=150x25
                              Role=AXStaticText | Position=(1222,1249) | Size=150x21 | Value=Mara Lindqvist
                        Role=AXButton | DOMClassList=VfPpkd-Bz112c-LgbsSe yHy1rc eT1oJ tWDL4c LffUNe | Title=Shrink this tile | Position=(3008,1245) | Size=28x29
                Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=aGWPv picrje | Position=(3032,1336) | Size=16x0
"""

    /// Grid of three, the second remote person marked.
    static let gridTomasMarked = """
=== window 0 ===
Role=AXWebArea | Title=Meet - abc-defg-hij | Position=(0,118) | Size=3440x1322
  Role=AXGroup | DOMClassList=tQj5Y ghyPEc IqBfM ecJEib EWZcud P9KVBf EIlDfe cjGgHb d8Etdd LcUz9d J0p3ve | Position=(0,118) | Size=3440x1322
    Role=AXGroup | DOMClassList=SSPGKf YHkHFb | Position=(0,118) | Size=3440x1322
      Role=AXGroup | DOMClassList=T4LgNb | Position=(0,118) | Size=3440x1322
        Role=AXGroup | DOMClassList=kFwPee | Position=(0,118) | Size=3440x1322
          Role=AXGroup | DOMClassList=cNfpK | Position=(0,118) | Size=3440x1322
            Role=AXGroup | DOMClassList=TQ3aBb | Position=(0,118) | Size=3440x1322
              Role=AXGroup | Subrole=AXLandmarkMain | DOMClassList=axUSnc P9KVBf | Position=(16,182) | Size=3032x1170
                Role=AXGroup | DOMClassList=dkjMxf i8wGAe iPFm3e MVbbRb tSl2vc | Position=(17,249) | Size=583x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(17,249) | Size=583x1036
                    Role=AXGroup | Position=(17,249) | Size=583x1037
                      Role=AXGroup | DOMClassList=tTdl5d MSqqjf | Position=(17,249) | Size=583x1036
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(242,745) | Size=45x44
                          Role=AXGroup | Position=(242,745) | Size=45x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=Pin Ines Duarte to your main screen | Position=(242,745) | Size=45x44
                        Role=AXGroup | DOMClassList=T7uFbc pfTHwd | Position=(286,745) | Size=45x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme lNa2Nc EXoIMe | Title=Mute Ines Duarte's microphone | Position=(286,745) | Size=45x44
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(330,745) | Size=45x44
                          Role=AXGroup | Position=(330,745) | Size=45x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=More options for Ines Duarte | Position=(330,745) | Size=45x44
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(17,1241) | Size=583x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(25,1241) | Size=131x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(33,1247) | Size=115x25
                            Role=AXGroup | Position=(33,1247) | Size=115x25
                              Role=AXStaticText | Position=(33,1249) | Size=115x21 | Value=Ines Duarte
                Role=AXGroup | DOMClassList=dkjMxf kssMZb iPFm3e MVbbRb tSl2vc | Position=(612,249) | Size=582x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(612,249) | Size=582x1036
                    Role=AXGroup | Position=(612,249) | Size=582x1037
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=tC2Wod ACcyyc iPFm3e fdKMD kssMZb v5h6Xc | Position=(612,249) | Size=582x1036
                      Role=AXGroup | DOMClassList=tTdl5d MSqqjf | Position=(612,249) | Size=582x1036
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(837,745) | Size=44x44
                          Role=AXGroup | Position=(837,745) | Size=44x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=Pin Tomas Berg to your main screen | Position=(837,745) | Size=44x44
                        Role=AXGroup | DOMClassList=T7uFbc pfTHwd | Position=(881,745) | Size=44x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme lNa2Nc EXoIMe | Title=Mute Tomas Berg's microphone | Position=(881,745) | Size=44x44
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(925,745) | Size=44x44
                          Role=AXGroup | Position=(925,745) | Size=44x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=More options for Tomas Berg | Position=(925,745) | Size=44x44
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(612,1241) | Size=582x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(620,1241) | Size=63x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(628,1247) | Size=47x25
                            Role=AXGroup | Position=(628,1247) | Size=47x25
                              Role=AXStaticText | Position=(628,1249) | Size=47x21 | Value=Tomas Berg
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=lH9pqf atLQQ iPFm3e kssMZb | Position=(1156,259) | Size=28x28
                Role=AXGroup | DOMClassList=dkjMxf iPFm3e MVbbRb tSl2vc | Position=(1206,249) | Size=1842x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(1206,249) | Size=1842x1036
                    Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=koV58 Zi94Db S7urwe | Position=(1206,249) | Size=1842x1036
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=LBDzPb | Position=(1206,249) | Size=1842x1036
                        Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=p2hjYe TPpRNe | Position=(1206,249) | Size=1842x1036
                          Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=Gv1mTb-aTv5jf Gv1mTb-PVLJEc | Position=(1206,249) | Size=1842x1036
                    Role=AXGroup | Position=(1206,249) | Size=1842x1037
                      Role=AXGroup | DOMClassList=tTdl5d MSqqjf | Position=(1206,249) | Size=1842x1036
                        Role=AXGroup | Position=(2061,745) | Size=44x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme EXoIMe | Title=Reframe | Position=(2061,745) | Size=44x44
                        Role=AXGroup | Position=(2105,745) | Size=44x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme EXoIMe | Title=Backgrounds and effects | Position=(2105,745) | Size=44x44
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(2149,745) | Size=44x44
                          Role=AXGroup | Position=(2149,745) | Size=44x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=More options for Mara Lindqvist | Position=(2149,745) | Size=44x44
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(1206,1241) | Size=1842x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(1214,1241) | Size=166x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(1222,1247) | Size=150x25
                            Role=AXGroup | Position=(1222,1247) | Size=150x25
                              Role=AXStaticText | Position=(1222,1249) | Size=150x21 | Value=Mara Lindqvist
                        Role=AXButton | DOMClassList=VfPpkd-Bz112c-LgbsSe yHy1rc eT1oJ tWDL4c LffUNe | Title=Shrink this tile | Position=(3008,1245) | Size=28x29
                Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=aGWPv picrje | Position=(3032,1336) | Size=16x0
"""

    /// Grid of three, the user's own tile marked.
    static let gridLocalMarked = """
=== window 0 ===
Role=AXWebArea | Title=Meet - abc-defg-hij | Position=(0,118) | Size=3440x1322
  Role=AXGroup | DOMClassList=tQj5Y ghyPEc IqBfM ecJEib EWZcud P9KVBf EIlDfe cjGgHb d8Etdd LcUz9d J0p3ve | Position=(0,118) | Size=3440x1322
    Role=AXGroup | DOMClassList=SSPGKf YHkHFb | Position=(0,118) | Size=3440x1322
      Role=AXGroup | DOMClassList=T4LgNb | Position=(0,118) | Size=3440x1322
        Role=AXGroup | DOMClassList=kFwPee | Position=(0,118) | Size=3440x1322
          Role=AXGroup | DOMClassList=cNfpK | Position=(0,118) | Size=3440x1322
            Role=AXGroup | DOMClassList=TQ3aBb | Position=(0,118) | Size=3440x1322
              Role=AXGroup | Subrole=AXLandmarkMain | DOMClassList=axUSnc P9KVBf | Position=(16,182) | Size=3032x1170
                Role=AXGroup | DOMClassList=dkjMxf i8wGAe iPFm3e MVbbRb tSl2vc | Position=(17,249) | Size=583x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(17,249) | Size=583x1036
                    Role=AXGroup | Position=(17,249) | Size=583x1037
                      Role=AXGroup | DOMClassList=tTdl5d MSqqjf | Position=(17,249) | Size=583x1036
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(242,745) | Size=45x44
                          Role=AXGroup | Position=(242,745) | Size=45x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=Pin Ines Duarte to your main screen | Position=(242,745) | Size=45x44
                        Role=AXGroup | DOMClassList=T7uFbc pfTHwd | Position=(286,745) | Size=45x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme lNa2Nc EXoIMe | Title=Mute Ines Duarte's microphone | Position=(286,745) | Size=45x44
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(330,745) | Size=45x44
                          Role=AXGroup | Position=(330,745) | Size=45x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=More options for Ines Duarte | Position=(330,745) | Size=45x44
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(17,1241) | Size=583x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(25,1241) | Size=131x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(33,1247) | Size=115x25
                            Role=AXGroup | Position=(33,1247) | Size=115x25
                              Role=AXStaticText | Position=(33,1249) | Size=115x21 | Value=Ines Duarte
                Role=AXGroup | DOMClassList=dkjMxf iPFm3e MVbbRb tSl2vc | Position=(612,249) | Size=582x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(612,249) | Size=582x1036
                    Role=AXGroup | Position=(612,249) | Size=582x1037
                      Role=AXGroup | DOMClassList=tTdl5d MSqqjf | Position=(612,249) | Size=582x1036
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(837,745) | Size=44x44
                          Role=AXGroup | Position=(837,745) | Size=44x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=Pin Tomas Berg to your main screen | Position=(837,745) | Size=44x44
                        Role=AXGroup | DOMClassList=T7uFbc pfTHwd | Position=(881,745) | Size=44x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme lNa2Nc EXoIMe | Title=Mute Tomas Berg's microphone | Position=(881,745) | Size=44x44
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(925,745) | Size=44x44
                          Role=AXGroup | Position=(925,745) | Size=44x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=More options for Tomas Berg | Position=(925,745) | Size=44x44
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(612,1241) | Size=582x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(620,1241) | Size=63x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(628,1247) | Size=47x25
                            Role=AXGroup | Position=(628,1247) | Size=47x25
                              Role=AXStaticText | Position=(628,1249) | Size=47x21 | Value=Tomas Berg
                Role=AXGroup | DOMClassList=dkjMxf kssMZb iPFm3e MVbbRb tSl2vc | Position=(1206,249) | Size=1842x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(1206,249) | Size=1842x1036
                    Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=koV58 Zi94Db S7urwe | Position=(1206,249) | Size=1842x1036
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=LBDzPb | Position=(1206,249) | Size=1842x1036
                        Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=p2hjYe TPpRNe | Position=(1206,249) | Size=1842x1036
                          Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=Gv1mTb-aTv5jf Gv1mTb-PVLJEc | Position=(1206,249) | Size=1842x1036
                    Role=AXGroup | Position=(1206,249) | Size=1842x1037
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=tC2Wod ACcyyc iPFm3e fdKMD kssMZb v5h6Xc | Position=(1206,249) | Size=1842x1036
                      Role=AXGroup | DOMClassList=tTdl5d MSqqjf | Position=(1206,249) | Size=1842x1036
                        Role=AXGroup | Position=(2061,745) | Size=44x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme EXoIMe | Title=Reframe | Position=(2061,745) | Size=44x44
                        Role=AXGroup | Position=(2105,745) | Size=44x44
                          Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme EXoIMe | Title=Backgrounds and effects | Position=(2105,745) | Size=44x44
                        Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(2149,745) | Size=44x44
                          Role=AXGroup | Position=(2149,745) | Size=44x44
                            Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=More options for Mara Lindqvist | Position=(2149,745) | Size=44x44
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(1206,1241) | Size=1842x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(1214,1241) | Size=166x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(1222,1247) | Size=150x25
                            Role=AXGroup | Position=(1222,1247) | Size=150x25
                              Role=AXStaticText | Position=(1222,1249) | Size=150x21 | Value=Mara Lindqvist
                        Role=AXButton | DOMClassList=VfPpkd-Bz112c-LgbsSe yHy1rc eT1oJ tWDL4c LffUNe | Title=Shrink this tile | Position=(3008,1245) | Size=28x29
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=lH9pqf atLQQ iPFm3e kssMZb | Position=(3010,259) | Size=28x28
                Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=aGWPv picrje | Position=(3032,1336) | Size=16x0
"""

    /// Grid of three with no button on any tile, so every name comes from the name label. The first remote person is marked.
    static let gridLabelsOnly = """
=== window 0 ===
Role=AXWebArea | Title=Meet - abc-defg-hij | Position=(0,118) | Size=3440x1322
  Role=AXGroup | DOMClassList=tQj5Y ghyPEc IqBfM ecJEib EWZcud P9KVBf EIlDfe cjGgHb d8Etdd LcUz9d J0p3ve | Position=(0,118) | Size=3440x1322
    Role=AXGroup | DOMClassList=SSPGKf YHkHFb | Position=(0,118) | Size=3440x1322
      Role=AXGroup | DOMClassList=T4LgNb | Position=(0,118) | Size=3440x1322
        Role=AXGroup | DOMClassList=kFwPee | Position=(0,118) | Size=3440x1322
          Role=AXGroup | DOMClassList=cNfpK | Position=(0,118) | Size=3440x1322
            Role=AXGroup | DOMClassList=TQ3aBb | Position=(0,118) | Size=3440x1322
              Role=AXGroup | Subrole=AXLandmarkMain | DOMClassList=axUSnc P9KVBf | Position=(16,182) | Size=3032x1170
                Role=AXGroup | DOMClassList=dkjMxf i8wGAe kssMZb iPFm3e MVbbRb tSl2vc | Position=(17,249) | Size=583x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(17,249) | Size=583x1036
                    Role=AXGroup | Position=(17,249) | Size=583x1037
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=tC2Wod ACcyyc iPFm3e fdKMD kssMZb v5h6Xc | Position=(17,249) | Size=583x1036
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(17,1241) | Size=583x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(25,1241) | Size=131x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(33,1247) | Size=115x25
                            Role=AXGroup | Position=(33,1247) | Size=115x25
                              Role=AXStaticText | Position=(33,1249) | Size=115x21 | Value=Ines Duarte
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=lH9pqf atLQQ iPFm3e kssMZb | Position=(562,259) | Size=28x28
                Role=AXGroup | DOMClassList=dkjMxf iPFm3e MVbbRb tSl2vc | Position=(612,249) | Size=582x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(612,249) | Size=582x1036
                    Role=AXGroup | Position=(612,249) | Size=582x1037
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(612,1241) | Size=582x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(620,1241) | Size=63x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(628,1247) | Size=47x25
                            Role=AXGroup | Position=(628,1247) | Size=47x25
                              Role=AXStaticText | Position=(628,1249) | Size=47x21 | Value=Tomas Berg
                Role=AXGroup | DOMClassList=dkjMxf iPFm3e MVbbRb tSl2vc | Position=(1206,249) | Size=1842x1036
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(1206,249) | Size=1842x1036
                    Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=koV58 Zi94Db S7urwe | Position=(1206,249) | Size=1842x1036
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=LBDzPb | Position=(1206,249) | Size=1842x1036
                        Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=p2hjYe TPpRNe | Position=(1206,249) | Size=1842x1036
                          Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=Gv1mTb-aTv5jf Gv1mTb-PVLJEc | Position=(1206,249) | Size=1842x1036
                    Role=AXGroup | Position=(1206,249) | Size=1842x1037
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(1206,1241) | Size=1842x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(1214,1241) | Size=166x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(1222,1247) | Size=150x25
                            Role=AXGroup | Position=(1222,1247) | Size=150x25
                              Role=AXStaticText | Position=(1222,1249) | Size=150x21 | Value=Mara Lindqvist
                        Role=AXButton | DOMClassList=VfPpkd-Bz112c-LgbsSe yHy1rc eT1oJ tWDL4c LffUNe | Title=Shrink this tile | Position=(3008,1245) | Size=28x29
                Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=aGWPv picrje | Position=(3032,1336) | Size=16x0
"""

    /// One remote person and the user's small floating tile, read before any client had set a flag. The remote person is marked.
    static let oneRemoteMarked = """
=== window 0 ===
Role=AXWebArea | Title=Meet - abc-defg-hij | Position=(0,118) | Size=3440x1322
  Role=AXGroup | DOMClassList=tQj5Y ghyPEc IqBfM ecJEib EWZcud P9KVBf EIlDfe cjGgHb d8Etdd LcUz9d J0p3ve | Position=(0,118) | Size=3440x1322
    Role=AXGroup | DOMClassList=SSPGKf YHkHFb | Position=(0,118) | Size=3440x1322
      Role=AXGroup | DOMClassList=T4LgNb | Position=(0,118) | Size=3440x1322
        Role=AXGroup | DOMClassList=kFwPee | Position=(0,118) | Size=3440x1322
          Role=AXGroup | DOMClassList=cNfpK | Position=(0,118) | Size=3440x1322
            Role=AXGroup | DOMClassList=TQ3aBb | Position=(0,118) | Size=3440x1322
              Role=AXGroup | Subrole=AXLandmarkMain | DOMClassList=axUSnc P9KVBf | Position=(16,182) | Size=3032x1170
                Role=AXGroup | DOMClassList=dkjMxf i8wGAe kssMZb iPFm3e MVbbRb tSl2vc | Position=(1203,182) | Size=659x1170
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(1203,182) | Size=659x1170
                    Role=AXGroup | Position=(1203,182) | Size=659x1171
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(1203,1308) | Size=659x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(1211,1308) | Size=131x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(1219,1314) | Size=115x25
                            Role=AXGroup | Position=(1219,1314) | Size=115x25
                              Role=AXStaticText | Position=(1219,1316) | Size=115x21 | Value=Ines Duarte
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=lH9pqf atLQQ iPFm3e kssMZb | Position=(1824,192) | Size=28x28
                Role=AXGroup | DOMClassList=aGWPv picrje | Position=(2798,1204) | Size=234x132
                  Role=AXGroup | DOMClassList=Gt2yUd xAAdmc anRTjc eQJ1qd | Position=(2798,1204) | Size=234x132
                    Role=AXGroup | DOMClassList=oZRSLe | Position=(2798,1204) | Size=234x132
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=koV58 Zi94Db S7urwe | Position=(2798,1204) | Size=234x132
                        Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=LBDzPb | Position=(2798,1204) | Size=234x132
                          Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=p2hjYe TPpRNe | Position=(2798,1204) | Size=234x132
                            Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=Gv1mTb-aTv5jf Gv1mTb-PVLJEc | Position=(2798,1204) | Size=234x132
                      Role=AXGroup | Position=(2798,1204) | Size=234x132
                        Role=AXGroup | DOMClassList=ZY8hPc eQJ1qd | Position=(2798,1307) | Size=234x29
                          Role=AXGroup | DOMClassList=OFfHfd urlhDe eQJ1qd | Position=(2802,1307) | Size=126x27
                            Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(2808,1312) | Size=114x17
                              Role=AXGroup | Position=(2808,1312) | Size=114x17
                                Role=AXStaticText | Position=(2808,1312) | Size=114x16 | Value=Mara Lindqvist
"""

    /// One remote person; only the floating tile of the user has the marker.
    static let oneRemoteLocalMarked = """
=== window 0 ===
Role=AXWebArea | Title=Meet - abc-defg-hij | Position=(0,118) | Size=3440x1322
  Role=AXGroup | DOMClassList=tQj5Y ghyPEc IqBfM ecJEib EWZcud P9KVBf EIlDfe cjGgHb d8Etdd LcUz9d J0p3ve | Position=(0,118) | Size=3440x1322
    Role=AXGroup | DOMClassList=SSPGKf YHkHFb | Position=(0,118) | Size=3440x1322
      Role=AXGroup | DOMClassList=T4LgNb | Position=(0,118) | Size=3440x1322
        Role=AXGroup | DOMClassList=kFwPee | Position=(0,118) | Size=3440x1322
          Role=AXGroup | DOMClassList=cNfpK | Position=(0,118) | Size=3440x1322
            Role=AXGroup | DOMClassList=TQ3aBb | Position=(0,118) | Size=3440x1322
              Role=AXGroup | Subrole=AXLandmarkMain | DOMClassList=axUSnc P9KVBf | Position=(16,182) | Size=3032x1170
                Role=AXGroup | DOMClassList=dkjMxf i8wGAe iPFm3e MVbbRb tSl2vc | Position=(1203,182) | Size=659x1170
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(1203,182) | Size=659x1170
                    Role=AXGroup | Position=(1203,182) | Size=659x1171
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(1203,1308) | Size=659x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(1211,1308) | Size=63x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(1219,1314) | Size=47x25
                            Role=AXGroup | Position=(1219,1314) | Size=47x25
                              Role=AXStaticText | Position=(1219,1316) | Size=47x21 | Value=Tomas Berg
                Role=AXGroup | DOMClassList=aGWPv picrje | Position=(2798,1204) | Size=234x132
                  Role=AXGroup | DOMClassList=Gt2yUd xAAdmc anRTjc eQJ1qd | Position=(2798,1204) | Size=234x132
                    Role=AXGroup | DOMClassList=oZRSLe | Position=(2798,1204) | Size=234x132
                      Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=koV58 Zi94Db S7urwe | Position=(2798,1204) | Size=234x132
                        Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=LBDzPb | Position=(2798,1204) | Size=234x132
                          Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=p2hjYe TPpRNe | Position=(2798,1204) | Size=234x132
                            Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=Gv1mTb-aTv5jf Gv1mTb-PVLJEc | Position=(2798,1204) | Size=234x132
                      Role=AXGroup | Position=(2798,1204) | Size=234x132
                        Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=tC2Wod ACcyyc eQJ1qd t9yCsb kssMZb | Position=(2798,1204) | Size=234x132
                        Role=AXGroup | DOMClassList=tTdl5d MSqqjf | Position=(2798,1204) | Size=234x132
                          Role=AXGroup | Position=(2849,1248) | Size=44x44
                            Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme EXoIMe | Title=Reframe | Position=(2849,1248) | Size=44x44
                          Role=AXGroup | Position=(2893,1248) | Size=44x44
                            Role=AXButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme EXoIMe | Title=Backgrounds and effects | Position=(2893,1248) | Size=44x44
                          Role=AXGroup | DOMClassList=tB5Jxf-xl07Ob-XxIAqe-OWXEXe-oYxtQd | Position=(2937,1248) | Size=44x44
                            Role=AXGroup | Position=(2937,1248) | Size=44x44
                              Role=AXPopUpButton | DOMClassList=VYBDae-Bz112c-LgbsSe VYBDae-Bz112c-LgbsSe-OWXEXe-SfQLQb-suEOdc hk9qKe N62YNe S5GDme S5GDme EXoIMe | Title=More options for Mara Lindqvist | Position=(2937,1248) | Size=44x44
                        Role=AXGroup | DOMClassList=ZY8hPc eQJ1qd | Position=(2798,1307) | Size=234x29
                          Role=AXGroup | DOMClassList=OFfHfd urlhDe eQJ1qd | Position=(2802,1307) | Size=126x27
                            Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(2808,1312) | Size=114x17
                              Role=AXGroup | Position=(2808,1312) | Size=114x17
                                Role=AXStaticText | Position=(2808,1312) | Size=114x16 | Value=Mara Lindqvist
                        Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=lH9pqf atLQQ eQJ1qd kssMZb | Position=(3000,1212) | Size=24x24
"""

    /// One remote person; the user's floating tile shows an avatar (no camera picture) and has the marker.
    static let floatingWithoutCamera = """
=== window 0 ===
Role=AXWebArea | Title=Meet - abc-defg-hij | Position=(0,118) | Size=3440x1322
  Role=AXGroup | DOMClassList=tQj5Y ghyPEc IqBfM ecJEib EWZcud P9KVBf EIlDfe cjGgHb d8Etdd LcUz9d J0p3ve | Position=(0,118) | Size=3440x1322
    Role=AXGroup | DOMClassList=SSPGKf YHkHFb | Position=(0,118) | Size=3440x1322
      Role=AXGroup | DOMClassList=T4LgNb | Position=(0,118) | Size=3440x1322
        Role=AXGroup | DOMClassList=kFwPee | Position=(0,118) | Size=3440x1322
          Role=AXGroup | DOMClassList=cNfpK | Position=(0,118) | Size=3440x1322
            Role=AXGroup | DOMClassList=TQ3aBb | Position=(0,118) | Size=3440x1322
              Role=AXGroup | Subrole=AXLandmarkMain | DOMClassList=axUSnc P9KVBf | Position=(16,182) | Size=3032x1170
                Role=AXGroup | DOMClassList=dkjMxf i8wGAe iPFm3e MVbbRb tSl2vc | Position=(307,182) | Size=660x1170
                  Role=AXGroup | DOMClassList=oZRSLe | Position=(307,182) | Size=660x1170
                    Role=AXGroup | Position=(307,182) | Size=660x1171
                      Role=AXGroup | DOMClassList=ZY8hPc iPFm3e | Position=(307,1308) | Size=660x45
                        Role=AXGroup | DOMClassList=OFfHfd urlhDe iPFm3e | Position=(315,1308) | Size=64x37
                          Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(323,1314) | Size=48x25
                            Role=AXGroup | Position=(323,1314) | Size=48x25
                              Role=AXStaticText | Position=(323,1316) | Size=48x21 | Value=Tomas Berg
                Role=AXGroup | DOMClassList=aGWPv picrje | Position=(2798,1204) | Size=234x132
                  Role=AXGroup | DOMClassList=Gt2yUd xAAdmc anRTjc eQJ1qd | Position=(2798,1204) | Size=234x132
                    Role=AXGroup | DOMClassList=oZRSLe | Position=(2798,1204) | Size=234x132
                      Role=AXGroup | Position=(2798,1204) | Size=234x132
                        Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=tC2Wod ACcyyc eQJ1qd t9yCsb kssMZb | Position=(2798,1204) | Size=234x132
                        Role=AXGroup | DOMClassList=ZY8hPc eQJ1qd | Position=(2798,1307) | Size=234x29
                          Role=AXGroup | DOMClassList=OFfHfd urlhDe eQJ1qd | Position=(2802,1307) | Size=126x27
                            Role=AXGroup | DOMClassList=XEazBc adnwBd | Position=(2808,1312) | Size=114x17
                              Role=AXGroup | Position=(2808,1312) | Size=114x17
                                Role=AXStaticText | Position=(2808,1312) | Size=114x16 | Value=Mara Lindqvist
                        Role=AXGroup | Subrole=AXEmptyGroup | DOMClassList=lH9pqf atLQQ eQJ1qd kssMZb | Position=(3000,1212) | Size=24x24
"""

    /// The saved page as the parser gets it. The reader of a real window hands over the web area.
    static func pages(_ dump: String) -> [CallNode] { TeamsFixtures.windows(dump) }
}
