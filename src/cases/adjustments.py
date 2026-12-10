"""
Ajustes que se le hicieron respecto al caso de cammesa
"""

# Topologia de Agua del Cajon
psspy.system_swd_data(1200,1202,"99",[1,1,1200,2], 0.0001,[0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0],"")
psspy.load_data_5(1200,r"""99""",[1,7,27,10,1,0,0],[0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0])
psspy.load_data_5(1202,r"""99""",[1,7,27,10,1,0,0],[0.0,0.0,0.0,0.0,0.0,0.0,0.0,0.0])
