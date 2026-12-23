import pathlib,re,subprocess,tempfile,sys
root=pathlib.Path(".")
ios=(root/"PhiLinGPSConnect.swift").exists()
path=root/("PhiLinGPSConnect.swift" if ios else "app/src/main/java/com/philin/gps/MainActivity.java")
s=path.read_text()
assert "afr_proxy" in s and "LIVE_O2_PROXY_UNCALIBRATED" in s
cases=[(7,1800,625,20,16.43),(7,1800,625,51,10.89),(3,1800,625,20,None),(5,1800,625,20,None),(0,1800,625,20,None),(7,0,625,20,None),(7,1800,0,20,None),(7,1800,625,52,None)]
with tempfile.TemporaryDirectory() as d:
    d=pathlib.Path(d)
    if ios:
        f=re.search(r"private func seatAFRProxy\([^\n]+\n.*?\n\}",s,re.S).group(0)
        rows=[]
        for flags,rpm,inj,o2,expected in cases:
            call=f"seatAFRProxy({flags},{rpm},{inj},{o2})"
            rows.append(f"precondition({call} == nil)" if expected is None else f"precondition(abs(({call} ?? -1)-{expected}) < 0.0001)")
        (d/"check.swift").write_text("import Foundation\n"+f+"\n"+"\n".join(rows)+"\nprint(\"Seat AFR proxy fixtures PASS\")\n")
        assert 'x["afr"]=proxy;x["afr_proxy"]=1;x["afr_verified"]=0' in s
        assert 'func correction(_ k:Int)->Double? { nil }' in s
        subprocess.run(["swift",str(d/"check.swift")],check=True)
    else:
        f=re.search(r"static double seatAFRProxy\([^\n]+\n.*?\n \}",s,re.S).group(0)
        rows=[]
        for flags,rpm,inj,o2,expected in cases:
            call=f"seatAFRProxy({flags},{rpm},{inj},{o2})"
            rows.append(f"if(!Double.isNaN({call}))throw new AssertionError();" if expected is None else f"if(Math.abs({call}-{expected})>0.0001)throw new AssertionError();")
        (d/"Check.java").write_text("class Check {\n"+f+"\npublic static void main(String[] args){\n"+"\n".join(rows)+"\nSystem.out.println(\"Seat AFR proxy fixtures PASS\");}}\n")
        assert 'x.put("afr",afr).put("afr_proxy",1).put("afr_verified",0)' in s
        assert 'double correction(int k){return Double.NaN;}' in s
        subprocess.run(["java",str(d/"Check.java")],check=True)
