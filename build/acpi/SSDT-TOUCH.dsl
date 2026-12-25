DefinitionBlock ("", "SSDT", 2, "LENOVO", "TPNLFIX", 0x00000001)
{
    External (\_SB.I2CA, DeviceObj)
    External (\_SB.GPIO, DeviceObj)
    External (\_SB.I2CA.TPNL.EBTX, IntObj)
    External (\PNVD, FieldUnitObj)
    External (\PNPD, FieldUnitObj)

    Scope (\_SB.I2CA)
    {
        Device (TPN2)
        {
            Name (_HID, "GTCH7503")  // _HID: Hardware ID (G2Touch, matches DSDT TPNL._INI)
            Name (_CID, "PNP0C50")   // _CID: HID Protocol Device (I2C bus)
            Name (_S0W, 0x03)        // _S0W: S0 Device Wake State

            Name (SBUF, ResourceTemplate ()
            {
                I2cSerialBusV2 (0x0010, ControllerInitiated, 0x00061A80,
                    AddressingMode7Bit, "\\_SB.I2CA",
                    0x00, ResourceConsumer, , Exclusive,
                    )
                GpioInt (Level, ActiveLow, Exclusive, PullNone, 0x0000,
                    "\\_SB.GPIO", 0x00, ResourceConsumer, ,
                    )
                    {   // Pin list
                        0x0020
                    }
            })

            Method (_STA, 0, NotSerialized)
            {
                If ((CondRefOf (\PNVD) && CondRefOf (\PNPD)))
                {
                    If (((\PNVD == 0x2A94) && (\PNPD == 0xA846)))
                    {
                        If (CondRefOf (\_SB.I2CA.TPNL.EBTX))
                        {
                            If ((\_SB.I2CA.TPNL.EBTX != Zero))
                            {
                                Return (Zero)
                            }
                        }

                        Return (0x0F)
                    }
                }

                Return (Zero)
            }

            Method (_CRS, 0, NotSerialized)
            {
                Return (SBUF)
            }

            Method (_DSW, 3, NotSerialized)
            {
            }

            Method (_PS0, 0, NotSerialized)
            {
            }

            Method (_PS3, 0, NotSerialized)
            {
            }

            Method (_DSM, 4, Serialized)
            {
                If ((Arg0 == ToUUID ("3cdff6f7-4267-4555-ad05-b30a3d8938de")))
                {
                    Switch (ToInteger (Arg2))
                    {
                        Case (0x00)
                        {
                            Switch (ToInteger (Arg1))
                            {
                                Case (0x01)
                                {
                                    Return (Buffer (0x01)
                                    {
                                        0x03
                                    })
                                }
                                Default
                                {
                                    Return (Buffer (0x01)
                                    {
                                        0x00
                                    })
                                }
                            }
                        }
                        Case (0x01)
                        {
                            Return (0x01)
                        }
                        Default
                        {
                            Return (0x00)
                        }
                    }
                }
                Else
                {
                    Return (Buffer (0x01)
                    {
                        0x00
                    })
                }
            }
        }
    }
}
