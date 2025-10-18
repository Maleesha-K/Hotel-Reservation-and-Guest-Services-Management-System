"""
Booking Service
Handles booking and reservation business logic
"""
from typing import Optional, Dict, Any, List
from datetime import datetime
from decimal import Decimal
import logging
import pymysql

from app.database.connection import DatabaseOperations, Database
from app.database.queries import (
    RoomQueries, GuestQueries, 
    RoomTypeQueries, LogQueries
)
from app.utils.helpers import DateTimeHelper, StringHelper
from app.utils.validators import Validators

logger = logging.getLogger(__name__)


class BookingService:
    """Booking service"""
    
    @staticmethod
    def check_room_availability(
        branch_id: int,
        type_id: int,
        check_in: datetime,
        check_out: datetime
    ) -> List[Dict[str, Any]]:
        """Check available rooms for given criteria"""
        try:
            is_valid, error_msg = Validators.validate_date_range(check_in, check_out)
            if not is_valid:
                raise ValueError(error_msg)
            
            # Use stored procedure to compute availability
            with Database.get_db_connection() as conn:
                cursor = conn.cursor()
                cursor.execute(
                    "CALL sp_GetAvailableRooms(%s,%s,%s,%s)",
                    (branch_id, type_id, check_in, check_out)
                )
                available_rooms = cursor.fetchall()
                conn.commit()
                cursor.close()
            
            logger.info(f"Found {len(available_rooms)} available rooms")
            return available_rooms
            
        except Exception as e:
            logger.error(f"Failed to check room availability: {e}")
            raise
    
    @staticmethod
    def create_booking(booking_data: Dict[str, Any], user_id: int) -> Optional[int]:
        """Create a new booking"""
        try:
            # Let database enforce all constraints via stored procedure
            from app.database.connection import Database
            with Database.get_db_connection() as conn:
                cursor = conn.cursor()
                # CALL sp_CreateBooking with OUT param as user var and fetch result
                cursor.execute(
                    "CALL sp_CreateBooking(%s,%s,%s,%s,%s,%s,@out_bookingID)",
                    (
                        booking_data['guestID'],
                        booking_data['branchID'],
                        booking_data['roomID'],
                        booking_data['checkInDate'],
                        booking_data['checkOutDate'],
                        booking_data['numGuests']
                    )
                )
                # First result set returns Message and bookingID
                result = cursor.fetchone()
                booking_id = None
                if result and 'bookingID' in result:
                    booking_id = result['bookingID']
                else:
                    # Fallback: read @out_bookingID
                    cursor.nextset()
                    cursor.execute("SELECT @out_bookingID AS bookingID")
                    out_row = cursor.fetchone()
                    booking_id = out_row['bookingID'] if out_row else None
                conn.commit()
                cursor.close()

            logger.info(f"Booking created via SP: ID {booking_id}")
            return booking_id
            
        except pymysql.err.InternalError as e:
            # Convert SQLSTATE '45000' to validation error
            logger.error(f"DB error during create_booking: {e}")
            raise ValueError(str(e))
        except Exception as e:
            logger.error(f"Failed to create booking: {e}")
            raise
    
    @staticmethod
    def get_booking_by_id(booking_id: int) -> Optional[Dict[str, Any]]:
        """Get booking by ID with full details"""
        try:
            query = """
                SELECT 
                    b.bookingID,
                    b.guestID,
                    b.branchID,
                    b.roomID,
                    b.rate,
                    b.checkInDate,
                    b.checkOutDate,
                    b.numGuests,
                    b.bookingStatus,
                    g.firstName,
                    g.lastName,
                    g.phone,
                    g.email,
                    r.roomNo,
                    rt.typeName,
                    br.branchLocation
                FROM Booking b
                JOIN Guest g ON b.guestID = g.guestID
                JOIN Room r ON b.roomID = r.roomID
                JOIN Room_Type rt ON r.typeID = rt.typeID
                JOIN Branch br ON b.branchID = br.branchID
                WHERE b.bookingID = %s
            """
            
            booking = DatabaseOperations.execute_query(
                query,
                (booking_id,),
                fetch_one=True
            )
            
            if booking:
                nights = DateTimeHelper.calculate_nights(
                    booking['checkInDate'],
                    booking['checkOutDate']
                )
                booking['nights'] = nights
                booking['bookingReference'] = StringHelper.generate_booking_reference(
                    booking['bookingID'],
                    booking['branchID']
                )
            
            return booking
            
        except Exception as e:
            logger.error(f"Failed to get booking: {e}")
            return None
    
    @staticmethod
    def get_bookings(
        branch_id: Optional[int] = None,
        status: Optional[str] = None,
        page: int = 1,
        page_size: int = 20
    ) -> List[Dict[str, Any]]:
        """Get bookings with filters - FIXED VERSION"""
        try:
            logger.info(f"Getting bookings - branch_id: {branch_id}, status: {status}, page: {page}, page_size: {page_size}")
            
            # Complete query with ALL required fields
            query = """
                SELECT 
                    b.bookingID,
                    b.guestID,
                    b.branchID,
                    b.roomID,
                    b.rate,
                    b.checkInDate,
                    b.checkOutDate,
                    b.numGuests,
                    b.bookingStatus,
                    g.firstName,
                    g.lastName,
                    g.phone,
                    g.email,
                    r.roomNo,
                    rt.typeName,
                    br.branchLocation
                FROM Booking b
                JOIN Guest g ON b.guestID = g.guestID
                JOIN Room r ON b.roomID = r.roomID
                JOIN Room_Type rt ON r.typeID = rt.typeID
                JOIN Branch br ON b.branchID = br.branchID
            """
            
            conditions = []
            params = []
            
            if branch_id:
                conditions.append("b.branchID = %s")
                params.append(branch_id)
            
            if status:
                conditions.append("b.bookingStatus = %s")
                params.append(status)
            
            if conditions:
                query += " WHERE " + " AND ".join(conditions)
            
            query += " ORDER BY b.checkInDate DESC"
            
            logger.info(f"Executing query: {query}")
            logger.info(f"With params: {params}")
            
            bookings = DatabaseOperations.execute_query(
                query,
                tuple(params),
                fetch_all=True
            )
            
            logger.info(f"Retrieved {len(bookings) if bookings else 0} bookings")
            return bookings
            
        except Exception as e:
            logger.error(f"Failed to get bookings: {e}")
            logger.exception("Full exception details:")
            raise
    
    @staticmethod
    def check_in(booking_id: int, user_id: int) -> bool:
        """Check in a guest"""
        try:
            from app.database.connection import Database
            with Database.get_db_connection() as conn:
                cursor = conn.cursor()
                cursor.execute("CALL sp_CheckInGuest(%s)", (booking_id,))
                conn.commit()
                cursor.close()
            logger.info(f"Check-in successful (SP) for booking {booking_id}")
            return True
                
        except pymysql.err.InternalError as e:
            logger.error(f"DB error during check_in: {e}")
            raise ValueError(str(e))
        except Exception as e:
            logger.error(f"Check-in failed: {e}")
            raise
    
    @staticmethod
    def check_out(booking_id: int, user_id: int) -> bool:
        """Check out a guest"""
        try:
            from app.database.connection import Database
            with Database.get_db_connection() as conn:
                cursor = conn.cursor()
                # Use user variables for OUT params
                cursor.execute("CALL sp_CheckOutGuest(%s, @out_invoiceID, @out_total)", (booking_id,))
                # Optionally read results
                cursor.nextset()
                cursor.execute("SELECT @out_invoiceID AS invoiceID, @out_total AS totalAmount")
                _ = cursor.fetchone()
                conn.commit()
                cursor.close()
            logger.info(f"Check-out successful (SP) for booking {booking_id}")
            return True
                
        except pymysql.err.InternalError as e:
            logger.error(f"DB error during check_out: {e}")
            raise ValueError(str(e))
        except Exception as e:
            logger.error(f"Check-out failed: {e}")
            raise
    
    @staticmethod
    def update_booking(
        booking_id: int,
        update_data: Dict[str, Any],
        user_id: int
    ) -> bool:
        """Update booking details"""
        try:
            booking = BookingService.get_booking_by_id(booking_id)
            if not booking:
                raise ValueError("Booking not found")
            
            if booking['bookingStatus'] not in ['Booked', 'CheckedIn']:
                raise ValueError("Cannot update cancelled or checked-out booking")
            
            check_in = update_data.get('checkInDate', booking['checkInDate'])
            check_out = update_data.get('checkOutDate', booking['checkOutDate'])
            
            is_valid, error_msg = Validators.validate_date_range(check_in, check_out)
            if not is_valid:
                raise ValueError(error_msg)
            
            # Delegate to stored procedure to apply checks
            from app.database.connection import Database
            with Database.get_db_connection() as conn:
                cursor = conn.cursor()
                cursor.execute(
                    "CALL sp_UpdateBooking(%s,%s,%s,%s)",
                    (
                        booking_id,
                        check_in,
                        check_out,
                        update_data.get('numGuests', booking['numGuests'])
                    )
                )
                affected_rows = 1
                conn.commit()
                cursor.close()
            
            DatabaseOperations.execute_insert(
                LogQueries.CREATE_LOG,
                (
                    booking['branchID'],
                    user_id,
                    booking_id,
                    'Update',
                    "Booking updated"
                )
            )
            
            logger.info(f"Booking {booking_id} updated")
            return affected_rows > 0
            
        except pymysql.err.InternalError as e:
            logger.error(f"DB error during update_booking: {e}")
            raise ValueError(str(e))
        except Exception as e:
            logger.error(f"Failed to update booking: {e}")
            raise
    
    @staticmethod
    def cancel_booking(booking_id: int, user_id: int) -> bool:
        """Cancel a booking"""
        try:
            from app.database.connection import Database
            with Database.get_db_connection() as conn:
                cursor = conn.cursor()
                cursor.execute("CALL sp_CancelBooking(%s)", (booking_id,))
                conn.commit()
                cursor.close()
            logger.info(f"Booking {booking_id} cancelled via SP")
            return True
            
        except pymysql.err.InternalError as e:
            logger.error(f"DB error during cancel_booking: {e}")
            raise ValueError(str(e))
        except Exception as e:
            logger.error(f"Failed to cancel booking: {e}")
            raise
    
    @staticmethod
    def get_todays_checkins(branch_id: int) -> List[Dict[str, Any]]:
        """Get bookings scheduled for check-in today"""
        try:
            query = """
                SELECT b.*, g.firstName, g.lastName, r.roomNo
                FROM Booking b
                JOIN Guest g ON b.guestID = g.guestID
                JOIN Room r ON b.roomID = r.roomID
                WHERE b.branchID = %s
                AND DATE(b.checkInDate) = CURDATE()
                AND b.bookingStatus = 'Booked'
            """
            return DatabaseOperations.execute_query(query, (branch_id,), fetch_all=True)
        except Exception as e:
            logger.error(f"Failed to get today's check-ins: {e}")
            raise
    
    @staticmethod
    def get_todays_checkouts(branch_id: int) -> List[Dict[str, Any]]:
        """Get bookings scheduled for check-out today"""
        try:
            query = """
                SELECT b.*, g.firstName, g.lastName, r.roomNo
                FROM Booking b
                JOIN Guest g ON b.guestID = g.guestID
                JOIN Room r ON b.roomID = r.roomID
                WHERE b.branchID = %s
                AND DATE(b.checkOutDate) = CURDATE()
                AND b.bookingStatus = 'CheckedIn'
            """
            return DatabaseOperations.execute_query(query, (branch_id,), fetch_all=True)
        except Exception as e:
            logger.error(f"Failed to get today's check-outs: {e}")
            raise